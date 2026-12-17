import Darwin
import Foundation

/// Errors thrown by a `PageSource` or the `oppi-view://` route parser.
enum PageSourceError: Error, Equatable, Sendable {
    /// Path escaped confinement, used disallowed traversal/encoding, matched a
    /// forbidden route, or was refused by server policy (HTTP 403).
    case forbidden
    /// File does not exist or is a directory (HTTP 404).
    case notFound
    /// Upstream read failed with an unexpected error (HTTP 500).
    case readFailed(String)
}

/// Read-only source of sibling files inside an HTML page's own folder.
protocol PageSource: Sendable {
    func read(relativePath: String) async throws -> (data: Data, mimeType: String)
}

/// Identifies a hosted HTML page's folder source and entry file name so
/// `HTMLRenderView` can serve it from `oppi-view://<uuid>/page/<entry>`.
struct SandboxWebPageContext: Sendable {
    let pageSource: any PageSource
    let entryRelativePath: String

    init?(pageSource: any PageSource, entryRelativePath: String) {
        guard let normalized = try? SandboxWebPathConfinement.normalizeRelativePath(entryRelativePath) else {
            return nil
        }
        self.pageSource = pageSource
        self.entryRelativePath = normalized
    }

    /// A page with no folder to read, such as a tool call's HTML output: its
    /// entry, named after `filePath` when that name is a plain file name, is
    /// the only file it loads.
    static func entryOnly(filePath: String?) -> Self {
        let fileName = filePath.map { SandboxWebPathConfinement.splitDirectoryAndFileName(for: $0).fileName }
        return fileName.flatMap { Self(pageSource: EntryOnlyPageSource(), entryRelativePath: $0) }
            ?? Self(normalizedEntry: "index.html", pageSource: EntryOnlyPageSource())
    }

    private init(normalizedEntry: String, pageSource: any PageSource) {
        self.pageSource = pageSource
        self.entryRelativePath = normalizedEntry
    }
}

/// The source of a page with no folder: the scheme handler serves its entry
/// from memory, and every other file is not found.
struct EntryOnlyPageSource: PageSource {
    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        throw PageSourceError.notFound
    }
}

/// Resolved route inside an `oppi-view://<view-host>/...` request.
enum SandboxWebRoute: Equatable, Sendable {
    case page(relativePath: String)
    case lib(name: String, version: String, relativePath: String)
    /// A CDN address the page wrote, `/cdn/<host>/<path>` (`SandboxWebCDN`).
    case cdn(host: String, path: String)
    /// The CDN addresses this view asked for that Oppi does not bundle, as JSON.
    case missingLibraries
}

/// Strict path confinement and route parsing for `oppi-view://` requests.
enum SandboxWebPathConfinement {
    private static let forbiddenCurrentFileRoutes = [
        "/files/current",
        "/files/current/sidecars",
        "/files/current/media-info",
        "/files/current/media-artwork",
    ]

    /// Validates and normalizes a relative path inside a page or library root.
    ///
    /// Refuses empty paths, null bytes, backslashes, absolute paths (`/` or `~`),
    /// scheme-like prefixes, `..` segments, percent-encoded traversal (`%2e%2e`,
    /// `%252e`, `%2f`, `%5c`), and `/files/current*` routes.
    static func normalizeRelativePath(_ raw: String) throws -> String {
        guard !raw.isEmpty else { throw PageSourceError.forbidden }
        if raw.contains("\0") || raw.contains("\\") {
            throw PageSourceError.forbidden
        }
        if raw.hasPrefix("/") || raw.hasPrefix("~") {
            throw PageSourceError.forbidden
        }

        // Reject percent-encoded traversal, slashes, backslashes, null bytes, or double-encoding
        // before decoding so `%2e%2e`, `%2E%2e`, `%252e%252e`, `%2f`, `%5c` never slip through.
        let loweredRaw = raw.lowercased()
        if loweredRaw.contains("%2e")
            || loweredRaw.contains("%2f")
            || loweredRaw.contains("%5c")
            || loweredRaw.contains("%00")
            || loweredRaw.contains("%25") {
            throw PageSourceError.forbidden
        }

        let decoded: String
        if raw.contains("%") {
            guard let unescaped = raw.removingPercentEncoding else {
                throw PageSourceError.forbidden
            }
            decoded = unescaped
        } else {
            decoded = raw
        }

        if decoded.isEmpty
            || decoded.contains("\0")
            || decoded.contains("\\")
            || decoded.hasPrefix("/")
            || decoded.hasPrefix("~") {
            throw PageSourceError.forbidden
        }

        let loweredDecoded = decoded.lowercased()
        if loweredDecoded.contains("%2e")
            || loweredDecoded.contains("%2f")
            || loweredDecoded.contains("%5c")
            || loweredDecoded.contains("%00") {
            throw PageSourceError.forbidden
        }

        let rawSegments = decoded.split(separator: "/", omittingEmptySubsequences: false)
        var normalized: [String] = []
        normalized.reserveCapacity(rawSegments.count)

        for (index, segment) in rawSegments.enumerated() {
            if segment.isEmpty {
                // Reject leading/double slashes; refuse trailing slash as a file path.
                throw PageSourceError.forbidden
            }
            if segment == "." {
                continue
            }
            if segment == ".." {
                throw PageSourceError.forbidden
            }
            if index == 0 && segment.contains(":") {
                // Reject URI schemes or Windows drive prefixes (e.g. "file:...", "C:...").
                throw PageSourceError.forbidden
            }
            normalized.append(String(segment))
        }

        guard !normalized.isEmpty else {
            throw PageSourceError.forbidden
        }

        let joined = normalized.joined(separator: "/")
        if isForbiddenCurrentFilePath("/" + joined) {
            throw PageSourceError.forbidden
        }
        return joined
    }

    /// Parses an `oppi-view://<expectedHost>/...` URL into a confined route.
    /// Inspects both `percentEncodedPath` and decoded segments to block encoded traversal.
    static func parseSchemeRoute(from url: URL, expectedHost: String) throws -> SandboxWebRoute {
        guard url.scheme?.lowercased() == SandboxWebHost.viewScheme,
              let host = url.host?.lowercased(),
              !host.isEmpty,
              host == expectedHost.lowercased()
        else {
            throw PageSourceError.forbidden
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw PageSourceError.forbidden
        }
        let encodedPath = components.percentEncodedPath
        guard encodedPath.hasPrefix("/") else {
            throw PageSourceError.forbidden
        }

        let loweredEncoded = encodedPath.lowercased()
        if loweredEncoded.contains("%2e")
            || loweredEncoded.contains("%2f")
            || loweredEncoded.contains("%5c")
            || loweredEncoded.contains("%00")
            || loweredEncoded.contains("%25") {
            throw PageSourceError.forbidden
        }

        let rawRelative = String(encodedPath.dropFirst())
        if rawRelative.hasPrefix("page/") {
            let tail = String(rawRelative.dropFirst("page/".count))
            let normalized = try normalizeRelativePath(tail)
            return .page(relativePath: normalized)
        }

        if rawRelative.hasPrefix("lib/") {
            let tail = String(rawRelative.dropFirst("lib/".count))
            let normalized = try normalizeRelativePath(tail)
            let parts = normalized.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else {
                throw PageSourceError.forbidden
            }
            let name = String(parts[0])
            let version = String(parts[1])
            let filePath = String(parts[2])
            guard !name.isEmpty, !version.isEmpty, !filePath.isEmpty else {
                throw PageSourceError.forbidden
            }
            return .lib(name: name, version: version, relativePath: filePath)
        }

        if rawRelative.hasPrefix("cdn/") {
            let tail = String(rawRelative.dropFirst("cdn/".count))
            let normalized = try normalizeRelativePath(tail)
            let parts = normalized.split(separator: "/", maxSplits: 1)
            guard parts.count == 2, SandboxWebCDN.hosts.contains(String(parts[0])) else {
                throw PageSourceError.forbidden
            }
            return .cdn(host: String(parts[0]), path: String(parts[1]))
        }

        if rawRelative == "oppi/missing" {
            return .missingLibraries
        }

        throw PageSourceError.forbidden
    }

    /// Splits a file path into its containing directory and entry file name.
    static func splitDirectoryAndFileName(for filePath: String) -> (directory: String, fileName: String) {
        let trimmed = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = trimmed as NSString
        let fileName = ns.lastPathComponent
        let dir = ns.deletingLastPathComponent
        if dir.isEmpty || dir == "." {
            return ("", fileName)
        }
        return (dir, fileName)
    }

    private static func isForbiddenCurrentFilePath(_ path: String) -> Bool {
        let lowered = path.lowercased()
        return forbiddenCurrentFileRoutes.contains { route in
            lowered == route || lowered.hasPrefix(route + "/") || lowered.hasSuffix(route)
        }
    }
}

/// MIME mapping for `oppi-view://` page assets and bundled libraries.
enum SandboxWebMIME {
    static func mimeType(forPath path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        return mimeType(forExtension: ext)
    }

    static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": "text/html"
        case "js", "mjs": "text/javascript"
        case "css": "text/css"
        case "json": "application/json"
        case "csv": "text/csv"
        case "tsv": "text/tab-separated-values"
        case "txt", "md", "markdown": "text/plain"
        case "xml": "application/xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "svg": "image/svg+xml"
        case "ico": "image/x-icon"
        case "avif": "image/avif"
        case "woff2": "font/woff2"
        case "woff": "font/woff"
        case "ttf": "font/ttf"
        case "otf": "font/otf"
        case "mp4", "m4v": "video/mp4"
        case "webm": "video/webm"
        case "mp3": "audio/mpeg"
        case "wav": "audio/wav"
        case "ogg": "audio/ogg"
        case "m4a": "audio/mp4"
        case "gltf": "model/gltf+json"
        case "glb": "model/gltf-binary"
        case "wasm": "application/wasm"
        default: "application/octet-stream"
        }
    }

    /// Formats `Content-Type` header with UTF-8 charset for text-based payloads.
    static func contentTypeHeader(for mimeType: String) -> String {
        if mimeType.contains(";") {
            return mimeType
        }
        if mimeType.hasPrefix("text/")
            || mimeType == "application/json"
            || mimeType == "image/svg+xml"
            || mimeType == "application/xml" {
            return "\(mimeType); charset=utf-8"
        }
        return mimeType
    }
}

/// Read-only `PageSource` confined to a local `file://` folder (e.g., This iPhone's
/// `Documents/<workspace>/<page-dir>`).
///
/// The root's real path is pinned when the source is made. Every read opens that
/// root and walks the normalized path one component at a time with
/// `openat(..., O_NOFOLLOW)`, so no symlink is followed anywhere below the root
/// (one is refused with `.forbidden`) and nothing swapped in after a check is read.
struct LocalFolderPageSource: PageSource {
    static let defaultMaxReadBytes = 20 * 1024 * 1024

    let rootURL: URL
    let maxBytes: Int
    /// The root's real path when the source was made; nil when it did not exist.
    private let rootRealPath: String?

    init(rootURL: URL, maxBytes: Int = defaultMaxReadBytes) {
        let rootURL = rootURL.standardizedFileURL
        self.rootURL = rootURL
        self.maxBytes = maxBytes
        let didAccess = rootURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { rootURL.stopAccessingSecurityScopedResource() }
        }
        self.rootRealPath = Self.realpathString(rootURL.path)
    }

    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        let normalized = try SandboxWebPathConfinement.normalizeRelativePath(relativePath)
        return try await Task.detached(priority: .userInitiated) { [self] in
            try readSync(normalizedRelativePath: normalized)
        }.value
    }

    /// Resolves a confined subdirectory inside `workspaceRoot` (e.g. a page's parent folder)
    /// without escaping `workspaceRoot` or following a symlink below it.
    static func confinedDirectoryURL(relativeDirectory: String, within workspaceRoot: URL) throws -> URL {
        let trimmed = relativeDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rootReal = realpathString(workspaceRoot.standardizedFileURL.path) else {
            throw PageSourceError.notFound
        }
        if trimmed.isEmpty || trimmed == "." {
            return URL(fileURLWithPath: rootReal, isDirectory: true)
        }
        let normalized = try SandboxWebPathConfinement.normalizeRelativePath(trimmed)
        let fd = try openConfined(normalizedRelativePath: normalized, rootRealPath: rootReal)
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw PageSourceError.readFailed("fstat error \(errno)")
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw PageSourceError.forbidden
        }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else {
            throw PageSourceError.readFailed("F_GETPATH error \(errno)")
        }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func readSync(
        normalizedRelativePath: String,
        within rootURL: URL,
        maxBytes: Int = defaultMaxReadBytes
    ) throws -> (data: Data, mimeType: String) {
        try Self(rootURL: rootURL, maxBytes: maxBytes)
            .readSync(normalizedRelativePath: normalizedRelativePath)
    }

    private func readSync(normalizedRelativePath: String) throws -> (data: Data, mimeType: String) {
        let didAccess = rootURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { rootURL.stopAccessingSecurityScopedResource() }
        }
        guard let rootRealPath else {
            throw PageSourceError.notFound
        }
        let fd = try Self.openConfined(normalizedRelativePath: normalizedRelativePath, rootRealPath: rootRealPath)
        defer { Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw PageSourceError.readFailed("fstat error \(errno)")
        }
        let fileType = info.st_mode & S_IFMT
        if fileType == S_IFDIR {
            throw PageSourceError.notFound
        }
        guard fileType == S_IFREG else {
            throw PageSourceError.forbidden
        }
        if info.st_size > Int64(maxBytes) {
            throw PageSourceError.forbidden
        }

        var data = Data()
        if info.st_size > 0 {
            data.reserveCapacity(Int(info.st_size))
        }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                if data.count + count > maxBytes {
                    throw PageSourceError.forbidden
                }
                data.append(buffer, count: count)
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw PageSourceError.readFailed("read error \(errno)")
            }
        }

        return (data, SandboxWebMIME.mimeType(forPath: normalizedRelativePath))
    }

    /// Opens `normalizedRelativePath` below the root, one component at a time
    /// from the root's directory descriptor. Every open (the root's included)
    /// refuses a symlink, and every component but the last must be a directory.
    /// The caller closes the returned descriptor.
    private static func openConfined(normalizedRelativePath: String, rootRealPath: String) throws -> Int32 {
        // No O_DIRECTORY: with it Darwin reports a symlink as ENOTDIR, not ELOOP.
        var fd = Darwin.open(rootRealPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw openError(errno) }
        let components = normalizedRelativePath.split(separator: "/")
        for component in components {
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(fd)
                throw PageSourceError.notFound
            }
            let next = String(component).withCString { openat(fd, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
            let nextErrno = errno
            Darwin.close(fd)
            guard next >= 0 else { throw openError(nextErrno) }
            fd = next
        }
        return fd
    }

    private static func openError(_ code: Int32) -> PageSourceError {
        switch code {
        case ENOENT, ENOTDIR, EISDIR: .notFound
        case ELOOP, EACCES, EPERM: .forbidden
        default: .readFailed("POSIX error \(code)")
        }
    }

    private static func realpathString(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// Read-only `PageSource` for an HTML page's folder on a paired server: a
/// workspace, revision or session folder, or a host folder (a host file, or a
/// file a session touched outside its workspace).
///
/// Every read is a confined relative path (`SandboxWebPathConfinement`) with no
/// segment starting with `.`, joined below the folder before `fetchBytes` sees
/// it, so a page never names a path outside its own folder or a dot file in it.
/// `fetchBytes` also gets the folder (`pageRoot`): the server holds the read to
/// it after symlinks and leaves credential files out, and the caller reads only
/// from a server that does (`FileViewerFileAccess.pageFolderRead`). A refusal
/// (HTTP 401/403) propagates as `PageSourceError.forbidden`.
struct ServerFolderPageSource: PageSource {
    typealias FetchBytes = @Sendable (_ path: String, _ pageRoot: String) async throws -> Data

    /// What every read's confined path is appended to: empty, `dir/`, `/abs/dir/` or `~/dir/`.
    let pathPrefix: String
    /// The folder as the server's `pageRoot` names it: `.`, `dir`, `/abs/dir` or `~/dir`.
    let pageRoot: String
    private let fetchBytes: FetchBytes

    /// Home folders too broad to read a page's files from; their subfolders are fine.
    private static let broadHomeFolders: Set<String> = ["desktop", "documents", "downloads", "library"]

    /// A folder relative to a workspace or session root. Nil for one that is
    /// absolute or leaves its root.
    init?(baseDirectory: String, fetchBytes: @escaping FetchBytes) {
        let trimmed = baseDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." {
            self.pathPrefix = ""
            self.pageRoot = "."
        } else {
            let relative = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            guard let normalized = try? SandboxWebPathConfinement.normalizeRelativePath(relative) else {
                return nil
            }
            self.pathPrefix = normalized + "/"
            self.pageRoot = normalized
        }
        self.fetchBytes = fetchBytes
    }

    /// A folder spelled as an absolute (`/…`) or home (`~/…`) path. Nil for any
    /// other spelling, or one with an empty, `.` or `..` component, a backslash
    /// or a NUL, so the prefix names exactly one folder; and nil for `/`, `~`
    /// and ~/Desktop, ~/Documents, ~/Downloads and ~/Library, whose pages load
    /// alone. The server refuses the same folders by their real path, also when
    /// spelled another way.
    init?(absoluteFolder: String, fetchBytes: @escaping FetchBytes) {
        let rest: Substring
        let root: String
        if absoluteFolder == "~" {
            (root, rest) = ("~/", "")
        } else if absoluteFolder.hasPrefix("~/") {
            (root, rest) = ("~/", absoluteFolder.dropFirst(2))
        } else if absoluteFolder.hasPrefix("/") {
            (root, rest) = ("/", absoluteFolder.dropFirst())
        } else {
            return nil
        }
        guard !absoluteFolder.contains("\0"), !absoluteFolder.contains("\\") else { return nil }
        let components = rest.isEmpty ? [] : rest.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        guard !components.isEmpty,
              !(root == "~/" && components.count == 1 && Self.broadHomeFolders.contains(components[0].lowercased()))
        else { return nil }
        let folder = root + components.joined(separator: "/")
        self.pathPrefix = folder + "/"
        self.pageRoot = folder
        self.fetchBytes = fetchBytes
    }

    func resolveServerPath(for relativePath: String) throws -> String {
        let normalized = try SandboxWebPathConfinement.normalizeRelativePath(relativePath)
        guard !normalized.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else {
            throw PageSourceError.forbidden
        }
        return pathPrefix + normalized
    }

    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        let serverPath = try resolveServerPath(for: relativePath)
        do {
            let data = try await fetchBytes(serverPath, pageRoot)
            return (data, SandboxWebMIME.mimeType(forPath: relativePath))
        } catch let error as PageSourceError {
            throw error
        } catch let APIError.server(status, _) {
            throw Self.mapHTTPStatus(status)
        } catch let APIError.codedServer(status, _, _) {
            throw Self.mapHTTPStatus(status)
        } catch {
            throw PageSourceError.readFailed(error.localizedDescription)
        }
    }

    private static func mapHTTPStatus(_ status: Int) -> PageSourceError {
        switch status {
        case 404: .notFound
        case 401, 403: .forbidden
        default: .readFailed("HTTP \(status)")
        }
    }
}

/// Bundled third-party library manifest (`protocol/libraries.json`) used for
/// `oppi-view://<id>/lib/<name>/<version>/<path>` serving and import-map generation.
struct SandboxWebLibraryManifest: Decodable, Sendable, Equatable {
    struct FileEntry: Decodable, Sendable, Equatable {
        let path: String
        let sha256: String?
        let bytes: Int?
    }

    struct Library: Decodable, Sendable, Equatable {
        let name: String
        let version: String
        let runtime: String
        let files: [FileEntry]
        let importMap: [String: String]

        var isWebRuntime: Bool { runtime == "web" }
    }

    let resources: String
    let libraries: [Library]

    static let empty = Self(resources: "", libraries: [])

    static func decode(from data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }

    static func loadBundled(bundle: Bundle = .main) -> Self {
        guard let url = bundle.url(forResource: "libraries", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let manifest = try? decode(from: data)
        else {
            return .empty
        }
        return manifest
    }

    /// The import-map entries of every `runtime == "web"` library, targeting
    /// `oppi-view://<viewHost>/lib/...`.
    func imports(forViewHost viewHost: String) -> [String: String] {
        var imports: [String: String] = [:]
        for library in libraries where library.isWebRuntime {
            for (specifier, target) in library.importMap {
                guard !specifier.isEmpty, !target.isEmpty else { continue }
                imports[specifier] = Self.resolvedImportTarget(
                    target,
                    libraryName: library.name,
                    libraryVersion: library.version,
                    viewHost: viewHost
                )
            }
        }
        return imports
    }

    /// Reads an allowlisted `runtime == "web"` library file from `resourceRootURL`
    /// (defaults to `Bundle.main.resourceURL`).
    func readLibraryFile(
        name: String,
        version: String,
        relativePath: String,
        resourceRootURL: URL? = Bundle.main.resourceURL
    ) throws -> (data: Data, mimeType: String) {
        let normalizedName = try SandboxWebPathConfinement.normalizeRelativePath(name)
        let normalizedVersion = try SandboxWebPathConfinement.normalizeRelativePath(version)
        let normalizedFile = try SandboxWebPathConfinement.normalizeRelativePath(relativePath)

        guard let library = libraries.first(where: {
            $0.isWebRuntime && $0.name == normalizedName && $0.version == normalizedVersion
        }) else {
            throw PageSourceError.notFound
        }

        guard let entry = matchingFileEntry(
            in: library,
            name: normalizedName,
            version: normalizedVersion,
            relativePath: normalizedFile
        ) else {
            throw PageSourceError.notFound
        }

        guard let rootURL = resourceRootURL else {
            throw PageSourceError.notFound
        }
        // Only the manifest's own path: never another bundle file of the same name.
        let (data, _) = try LocalFolderPageSource.readSync(
            normalizedRelativePath: try SandboxWebPathConfinement.normalizeRelativePath(entry.path),
            within: rootURL
        )
        return (data, SandboxWebMIME.mimeType(forPath: normalizedFile))
    }

    private func matchingFileEntry(
        in library: Library,
        name: String,
        version: String,
        relativePath: String
    ) -> FileEntry? {
        let expectedSuffixes = [
            "Libraries/\(name)/\(version)/\(relativePath)",
            "\(name)/\(version)/\(relativePath)",
            relativePath,
        ]
        return library.files.first { entry in
            expectedSuffixes.contains(entry.path)
        }
    }

    private static func resolvedImportTarget(
        _ target: String,
        libraryName: String,
        libraryVersion: String,
        viewHost: String
    ) -> String {
        let base = "\(SandboxWebHost.viewScheme)://\(viewHost)"
        if target.hasPrefix("/lib/") {
            return "\(base)\(target)"
        }
        if target.hasPrefix("lib/") {
            return "\(base)/\(target)"
        }
        let trimmed = target.hasPrefix("/") ? String(target.dropFirst()) : target
        return "\(base)/lib/\(libraryName)/\(libraryVersion)/\(trimmed)"
    }
}
