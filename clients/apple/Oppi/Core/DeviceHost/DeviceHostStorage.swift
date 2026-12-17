import CryptoKit
import Darwin
import Foundation

/// On-device storage layout for the in-process host:
/// - Workspace folders live under `Documents/<workspace>` so they appear in the Files app
///   under "On My iPhone › Oppi".
/// - Session SQLite stores and host metadata live under `Application Support/Oppi/DeviceHost/`,
///   beside but strictly outside every workspace folder.
struct DeviceHostStorage: Sendable, Equatable {
    enum PathError: Error, Equatable, LocalizedError {
        case invalidPath
        case outsideWorkspace
        case notFound
        case isDirectory
        case fileTooLarge(maxBytes: Int)

        var errorDescription: String? {
            switch self {
            case .invalidPath: "Invalid file path"
            case .outsideWorkspace: "Path escapes workspace folder"
            case .notFound: "File or directory not found"
            case .isDirectory: "Path is a directory"
            case .fileTooLarge(let maxBytes): "File exceeds on-device read limit (\(maxBytes) bytes)"
            }
        }
    }

    /// Cap on in-memory reads through `/files/current` (20 MiB). `Documents/` is user-accessible
    /// in Files.app, so reading unbounded files into `Data` would risk OOM.
    static let defaultMaxReadBytes = 20 * 1024 * 1024

    /// Root holding user-visible workspace folders (`Documents/` in the iOS app container).
    let workspacesRootURL: URL
    /// Root holding SQLite session stores (`Application Support/Oppi/DeviceHost/stores/`).
    let storesRootURL: URL

    init(workspacesRootURL: URL, storesRootURL: URL) {
        self.workspacesRootURL = workspacesRootURL.standardizedFileURL
        self.storesRootURL = storesRootURL.standardizedFileURL
    }

    static func appDefault(fileManager: FileManager = .default) -> Self {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory.appendingPathComponent("OppiDocuments", isDirectory: true)
        let appSupport = AppLibrary.applicationSupport(fileManager: fileManager)
        let stores = appSupport
            .appendingPathComponent("DeviceHost", isDirectory: true)
            .appendingPathComponent("stores", isDirectory: true)
        return Self(workspacesRootURL: documents, storesRootURL: stores)
    }

    /// Host metadata root (`Application Support/Oppi/DeviceHost/`), parent of `storesRootURL`.
    var hostMetadataRootURL: URL {
        storesRootURL.deletingLastPathComponent().standardizedFileURL
    }

    /// Persisted workspace registry (`Application Support/Oppi/DeviceHost/workspaces.json`).
    var workspacesRegistryURL: URL {
        hostMetadataRootURL.appendingPathComponent("workspaces.json", isDirectory: false).standardizedFileURL
    }

    /// Persisted default model selection (`Application Support/Oppi/DeviceHost/default-model.json`).
    var defaultModelURL: URL {
        hostMetadataRootURL.appendingPathComponent("default-model.json", isDirectory: false).standardizedFileURL
    }

    /// Which built-in on-device plugins are on (`DeviceHostLocalAssist`).
    var builtInPluginsURL: URL {
        hostMetadataRootURL.appendingPathComponent("built-in-plugins.json", isDirectory: false).standardizedFileURL
    }

    /// Cached OpenRouter `/models/user` allowed model ids (never stores credentials).
    var openRouterAllowedModelsURL: URL {
        hostMetadataRootURL
            .appendingPathComponent("openrouter-allowed-models.json", isDirectory: false)
            .standardizedFileURL
    }

    /// The provider host runtime's empty working folder (`DeviceProviderHost`); it holds no files.
    var providerHostURL: URL {
        hostMetadataRootURL.appendingPathComponent("provider-host", isDirectory: true).standardizedFileURL
    }

    /// Persisted user-configured custom model endpoints (non-secret metadata only; keys stay in Keychain).
    var modelEndpointsURL: URL {
        hostMetadataRootURL
            .appendingPathComponent("model-endpoints.json", isDirectory: false)
            .standardizedFileURL
    }

    /// Workspace folder URL inside `workspacesRootURL` (visible in Files under On My iPhone › Oppi).
    func workspaceURL(folderName: String) -> URL {
        let safe = Self.sanitizedFolderName(folderName)
        return workspacesRootURL.appendingPathComponent(safe, isDirectory: true).standardizedFileURL
    }

    /// User-facing display path for a workspace folder under `workspacesRootURL` (`~/Documents/<folder>`).
    static func displayPath(forFolderName folderName: String) -> String {
        "~/Documents/\(folderName)"
    }

    /// Parses a client-supplied folder path (`~/Documents/<name>` or `<workspacesRoot>/<name>`)
    /// into a single direct child folder name under `workspacesRootURL`, without touching the
    /// filesystem outside `workspacesRootURL`.
    func directWorkspaceFolderName(from rawPath: String) -> String? {
        var trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }

        let candidateName: String
        if trimmed.hasPrefix("~/Documents/") {
            candidateName = String(trimmed.dropFirst("~/Documents/".count))
        } else {
            let rootPath = workspacesRootURL.standardizedFileURL.path
            let rootReal = Self.realpath(rootPath)
            let prefixes = [rootPath, rootReal].compactMap { $0 }.map {
                $0.hasSuffix("/") ? $0 : $0 + "/"
            }
            if let prefix = prefixes.first(where: { trimmed.hasPrefix($0) }) {
                candidateName = String(trimmed.dropFirst(prefix.count))
            } else {
                return nil
            }
        }

        guard !candidateName.isEmpty,
              !candidateName.contains("/"),
              candidateName != ".",
              candidateName != "..",
              !candidateName.hasPrefix("."),
              Self.sanitizedFolderName(candidateName) == candidateName else {
            return nil
        }
        return candidateName
    }

    /// Resolves and verifies an existing workspace folder directly under `workspacesRootURL`
    /// using `verifyWorkspaceDirectory` rules (real directory via `lstat`, no symlinks).
    func resolveExistingWorkspaceFolderName(forHostMount rawPath: String) throws -> String {
        guard let folderName = directWorkspaceFolderName(from: rawPath) else {
            throw PathError.outsideWorkspace
        }
        let folderURL = workspaceURL(folderName: folderName)
        try verifyWorkspaceDirectory(folderURL)
        return folderName
    }

    /// Validates a folder path confined to direct children of `workspacesRootURL`.
    func hostPathStatus(rawPath: String) -> HostPathStatus {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return HostPathStatus(
                path: "",
                resolvedPath: "",
                exists: false,
                isDirectory: false,
                isFile: false,
                issue: "missing",
                message: "Path required"
            )
        }
        guard let folderName = directWorkspaceFolderName(from: trimmed) else {
            return HostPathStatus(
                path: trimmed,
                resolvedPath: "",
                exists: false,
                isDirectory: false,
                isFile: false,
                issue: "inaccessible",
                message: "Choose a folder directly inside Files › Oppi"
            )
        }

        let candidateURL = workspaceURL(folderName: folderName)
        var info = stat()
        guard lstat(candidateURL.path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR {
                return HostPathStatus(
                    path: trimmed,
                    resolvedPath: candidateURL.path,
                    exists: false,
                    isDirectory: false,
                    isFile: false,
                    issue: "missing",
                    message: "Path does not exist: \(trimmed)"
                )
            }
            return HostPathStatus(
                path: trimmed,
                resolvedPath: candidateURL.path,
                exists: false,
                isDirectory: false,
                isFile: false,
                issue: "inaccessible",
                message: "Path is not accessible: \(trimmed)"
            )
        }

        let fileType = info.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return HostPathStatus(
                path: trimmed,
                resolvedPath: "",
                exists: false,
                isDirectory: false,
                isFile: false,
                issue: "inaccessible",
                message: "Symbolic links are not supported on this device"
            )
        }
        if fileType != S_IFDIR {
            return HostPathStatus(
                path: trimmed,
                resolvedPath: candidateURL.path,
                exists: true,
                isDirectory: false,
                isFile: fileType == S_IFREG,
                issue: "not_directory",
                message: "Path is not a directory: \(trimmed)"
            )
        }

        do {
            try verifyWorkspaceDirectory(candidateURL)
        } catch {
            return HostPathStatus(
                path: trimmed,
                resolvedPath: "",
                exists: false,
                isDirectory: false,
                isFile: false,
                issue: "inaccessible",
                message: "Path is not accessible: \(trimmed)"
            )
        }

        let resolved = Self.realpath(candidateURL.path) ?? candidateURL.path
        return HostPathStatus(
            path: trimmed,
            resolvedPath: resolved,
            exists: true,
            isDirectory: true,
            isFile: false,
            issue: nil,
            message: nil
        )
    }

    /// Lists real directories directly inside `workspacesRootURL` that are not already workspaces.
    /// Excludes hidden entries, files, symlinks, and any entry that fails `verifyWorkspaceDirectory`.
    func listCandidateWorkspaceDirectories(
        excludingFolderNames: Set<String>,
        fileManager: FileManager = .default
    ) -> [HostDirectory] {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: workspacesRootURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return []
        }

        let excludedNames = Set(excludingFolderNames.map { $0.lowercased() })
        let excludedRealpaths = Set(
            excludingFolderNames.compactMap { Self.realpath(workspaceURL(folderName: $0).path) }
        )

        var results: [HostDirectory] = []
        for entry in entries {
            let name = entry.lastPathComponent
            guard !name.isEmpty,
                  !name.hasPrefix("."),
                  Self.sanitizedFolderName(name) == name,
                  !excludedNames.contains(name.lowercased()) else {
                continue
            }

            let candidateURL = workspacesRootURL.appendingPathComponent(name, isDirectory: true).standardizedFileURL
            do {
                try verifyWorkspaceDirectory(candidateURL)
            } catch {
                continue
            }

            if let candidateReal = Self.realpath(candidateURL.path),
               excludedRealpaths.contains(candidateReal) {
                continue
            }

            var agentsInfo = stat()
            let agentsPath = candidateURL.appendingPathComponent("AGENTS.md", isDirectory: false).path
            let hasAgentsMd = lstat(agentsPath, &agentsInfo) == 0 && (agentsInfo.st_mode & S_IFMT) == S_IFREG

            results.append(HostDirectory(
                path: Self.displayPath(forFolderName: name),
                name: name,
                isGitRepo: false,
                gitRemote: nil,
                hasAgentsMd: hasAgentsMd,
                projectType: nil,
                language: nil
            ))
        }

        results.sort {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return results
    }

    /// Disambiguates a sanitized workspace folder name against already-used folder names so
    /// colliding display names (`"a/b"` vs `"a:b"`, `"."` vs `"Workspace"`) get distinct folders.
    func uniqueWorkspaceFolderName(
        desired: String,
        existingFolderNames: Set<String>,
        fileManager: FileManager = .default
    ) -> String {
        let base = Self.sanitizedFolderName(desired)
        let lowerExisting = Set(existingFolderNames.map { $0.lowercased() })
        var candidate = base
        var suffix = 2
        while lowerExisting.contains(candidate.lowercased())
            || Self.pathExistsOrSymlink(workspacesRootURL.appendingPathComponent(candidate).path, fileManager: fileManager) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    /// Directory holding a workspace's per-session SQLite stores and `sessions.json` index,
    /// strictly outside `Documents/`.
    func workspaceStoreDirectoryURL(workspaceId: String) -> URL {
        let safe = Self.sanitizedFolderName(workspaceId)
        return storesRootURL.appendingPathComponent(safe, isDirectory: true).standardizedFileURL
    }

    /// Per-workspace session metadata JSON (`<storesRoot>/<workspaceId>/sessions.json`).
    func workspaceSessionsIndexURL(workspaceId: String) -> URL {
        workspaceStoreDirectoryURL(workspaceId: workspaceId)
            .appendingPathComponent("sessions.json", isDirectory: false)
            .standardizedFileURL
    }

    /// Per-session store directory (`<storesRoot>/<workspaceId>/<sessionId>/`), removed wholesale on delete.
    func sessionStoreDirectoryURL(workspaceId: String, sessionId: String) -> URL {
        let safeSession = Self.sanitizedFolderName(sessionId)
        return workspaceStoreDirectoryURL(workspaceId: workspaceId)
            .appendingPathComponent(safeSession, isDirectory: true)
            .standardizedFileURL
    }

    /// Per-session SQLite file (`<storesRoot>/<workspaceId>/<sessionId>/session.sqlite`).
    func sessionStoreURL(workspaceId: String, sessionId: String) -> URL {
        sessionStoreDirectoryURL(workspaceId: workspaceId, sessionId: sessionId)
            .appendingPathComponent("session.sqlite", isDirectory: false)
            .standardizedFileURL
    }

    /// Verifies that `folderURL` is a real directory (not a symlink or file) whose canonical path
    /// sits directly under `realpath(workspacesRootURL)`.
    func verifyWorkspaceDirectory(_ folderURL: URL) throws {
        let path = folderURL.standardizedFileURL.path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw PathError.notFound
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw PathError.outsideWorkspace
        }
        guard let rootReal = Self.realpath(workspacesRootURL.path),
              let folderReal = Self.realpath(path) else {
            throw PathError.outsideWorkspace
        }
        let parentReal = URL(fileURLWithPath: folderReal).deletingLastPathComponent().path
        guard parentReal == rootReal, folderReal != rootReal else {
            throw PathError.outsideWorkspace
        }
    }

    /// Ensure both the workspace directory and the store parent directory exist, refusing any
    /// workspace folder that is not a real directory directly under `workspacesRootURL`.
    func ensureDirectories(workspaceFolderName: String, fileManager: FileManager = .default) throws -> (workspaceURL: URL, storeParentURL: URL) {
        try fileManager.createDirectory(at: workspacesRootURL, withIntermediateDirectories: true)
        let wsURL = workspaceURL(folderName: workspaceFolderName)
        var info = stat()
        if lstat(wsURL.path, &info) == 0 {
            try verifyWorkspaceDirectory(wsURL)
        } else {
            try fileManager.createDirectory(at: wsURL, withIntermediateDirectories: false)
            try verifyWorkspaceDirectory(wsURL)
        }
        try fileManager.createDirectory(at: storesRootURL, withIntermediateDirectories: true)
        return (wsURL, storesRootURL)
    }

    private static func pathExistsOrSymlink(_ path: String, fileManager: FileManager) -> Bool {
        var info = stat()
        if lstat(path, &info) == 0 { return true }
        return fileManager.fileExists(atPath: path)
    }

    /// Resolve a workspace-relative path, confining it strictly within `workspaceRoot`.
    /// Symlinks (including symlinked parent directories for non-existent paths and dangling
    /// symlinks) and `..` segments that escape `workspaceRoot` throw `.outsideWorkspace`.
    static func confinedURL(
        relativePath: String,
        within workspaceRoot: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("\0") { throw PathError.invalidPath }

        let rootPath = Self.realpath(workspaceRoot.path)
            ?? workspaceRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalRoot = URL(fileURLWithPath: rootPath, isDirectory: true)

        // Empty or "/" refers to the workspace root itself.
        let cleaned = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        if cleaned.isEmpty {
            return canonicalRoot
        }

        var components: [Substring] = []
        for component in rootPath.split(separator: "/", omittingEmptySubsequences: true) {
            components.append(component)
        }
        for segment in cleaned.split(separator: "/", omittingEmptySubsequences: true) {
            if segment == "." { continue }
            if segment == ".." { throw PathError.outsideWorkspace }
            components.append(segment)
        }

        let lexical = "/" + components.joined(separator: "/")
        guard Self.isInside(lexical, root: rootPath) else {
            throw PathError.outsideWorkspace
        }

        let resolvedPath = try Self.realPathThroughDeepestExistingAncestor(
            lexical: lexical,
            components: components
        )
        guard Self.isInside(resolvedPath, root: rootPath) else {
            throw PathError.outsideWorkspace
        }
        return URL(fileURLWithPath: resolvedPath)
    }

    private static func isInside(_ path: String, root: String) -> Bool {
        if root == "/" { return path.hasPrefix("/") }
        return path == root || path.hasPrefix(root + "/")
    }

    /// Mirrors `ConfinedFileSystem.realPath` in `PiDeviceKit`: resolves symbolic links through
    /// the deepest existing ancestor using `lstat` + `Darwin.realpath` and refuses dangling links.
    private static func realPathThroughDeepestExistingAncestor(
        lexical: String,
        components: [Substring]
    ) throws -> String {
        var info = stat()
        if lstat(lexical, &info) == 0 {
            guard let real = Self.realpath(lexical) else {
                // Dangling symbolic link: refuse rather than follow it outside confinement.
                throw PathError.outsideWorkspace
            }
            return real
        }
        var existing = components.count - 1
        while existing > 0 {
            let ancestor = "/" + components[..<existing].joined(separator: "/")
            if lstat(ancestor, &info) == 0 {
                guard let real = Self.realpath(ancestor) else {
                    throw PathError.outsideWorkspace
                }
                let suffix = components[existing...].joined(separator: "/")
                return real == "/" ? "/\(suffix)" : "\(real)/\(suffix)"
            }
            existing -= 1
        }
        return lexical
    }

    static func realpath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// SHA-256 ETag computed over raw response bytes so same-length renames never collide.
    static func sha256ETag(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "\"sha256-\(hex)\""
    }

    /// List entries inside a directory confined to `workspaceRoot`.
    static func listDirectory(
        relativePath: String,
        within workspaceRoot: URL,
        after: String? = nil,
        limit: Int = 1_000,
        fileManager: FileManager = .default
    ) throws -> DirectoryListingResponse {
        let target = try confinedURL(relativePath: relativePath, within: workspaceRoot, fileManager: fileManager)
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: target.path, isDirectory: &isDir) else {
            throw PathError.notFound
        }
        guard isDir.boolValue else {
            throw PathError.invalidPath
        }

        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let urls = try fileManager.contentsOfDirectory(
            at: target,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants]
        )

        let normalizedDir = normalizeRelativeDir(relativePath)
        var entries: [FileEntry] = []
        entries.reserveCapacity(urls.count)
        for url in urls {
            let name = url.lastPathComponent
            guard !name.isEmpty, name != ".DS_Store" else { continue }
            let values = try? url.resourceValues(forKeys: Set(keys))
            let entryIsDir = values?.isDirectory ?? false
            let size = entryIsDir ? 0 : (values?.fileSize ?? 0)
            let modifiedMs = Int(((values?.contentModificationDate ?? Date()).timeIntervalSince1970 * 1000).rounded())
            let relPath = normalizedDir.isEmpty ? name : "\(normalizedDir)/\(name)"
            entries.append(FileEntry(
                name: name,
                type: entryIsDir ? .directory : .file,
                size: size,
                modifiedAt: modifiedMs,
                path: relPath
            ))
        }

        // Directories first, then alphabetical by name (matches server directory-listing.ts).
        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let startIndex: Int
        if let after, !after.isEmpty, let matchIndex = entries.firstIndex(where: { $0.name == after }) {
            startIndex = matchIndex + 1
        } else {
            startIndex = 0
        }

        let remaining = entries.dropFirst(startIndex)
        let page = Array(remaining.prefix(limit))
        let truncated = remaining.count > page.count
        let next = truncated ? page.last?.name : nil

        return DirectoryListingResponse(
            path: normalizedDir,
            entries: page,
            truncated: truncated,
            next: next
        )
    }

    /// Build a flat relative-path file index under `workspaceRoot`.
    static func buildFileIndex(
        within workspaceRoot: URL,
        maxPaths: Int = 5_000,
        fileManager: FileManager = .default
    ) throws -> FileIndexResponse {
        let canonicalRoot = workspaceRoot.resolvingSymlinksInPath().standardizedFileURL
        var paths: [String] = []
        var truncated = false

        func walk(_ directory: URL, prefix: String) throws {
            let entries = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for entry in entries {
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { continue }
                let name = entry.lastPathComponent
                guard !name.isEmpty, name != ".DS_Store" else { continue }
                let relative = prefix.isEmpty ? name : "\(prefix)/\(name)"
                if values?.isDirectory == true {
                    try walk(entry, prefix: relative)
                    if truncated { return }
                } else {
                    paths.append(relative)
                    if paths.count >= maxPaths {
                        truncated = true
                        return
                    }
                }
            }
        }

        try walk(canonicalRoot, prefix: "")
        paths.sort()
        return FileIndexResponse(paths: paths, truncated: truncated)
    }

    /// Read a confined file via `O_RDONLY | O_NOFOLLOW` + `fstat` (enforcing `maxBytes` before
    /// loading into memory and preventing post-check symlink swaps) and compute its ETag metadata.
    static func readFile(
        relativePath: String,
        within workspaceRoot: URL,
        maxBytes: Int = defaultMaxReadBytes,
        fileManager: FileManager = .default
    ) throws -> (data: Data, etag: String, mimeType: String) {
        let url = try confinedURL(relativePath: relativePath, within: workspaceRoot, fileManager: fileManager)
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            switch errno {
            case ENOENT:
                throw PathError.notFound
            case ELOOP:
                throw PathError.outsideWorkspace
            case EISDIR:
                throw PathError.isDirectory
            default:
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        defer { Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let fileType = info.st_mode & S_IFMT
        if fileType == S_IFDIR {
            throw PathError.isDirectory
        }
        guard fileType == S_IFREG else {
            throw PathError.invalidPath
        }
        if info.st_size > Int64(maxBytes) {
            throw PathError.fileTooLarge(maxBytes: maxBytes)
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
                    throw PathError.fileTooLarge(maxBytes: maxBytes)
                }
                data.append(buffer, count: count)
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }

        let mtimeSec = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        let mtimeMs = Int64((mtimeSec * 1000).rounded())
        let etag = "\"\(data.count)-\(mtimeMs)\""
        return (data, etag, Self.mimeType(for: url.pathExtension))
    }

    private static func normalizeRelativeDir(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("/") { trimmed.removeFirst() }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    static func sanitizedFolderName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let replaced = trimmed.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if replaced.isEmpty || replaced == "." || replaced == ".." {
            return DeviceHostIdentity.defaultWorkspaceName
        }
        return replaced
    }

    static func mimeType(for pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "html", "htm": "text/html; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "ts", "tsx": "text/typescript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "json": "application/json; charset=utf-8"
        case "md", "markdown": "text/markdown; charset=utf-8"
        case "txt", "log", "swift", "py", "sh", "yaml", "yml", "toml": "text/plain; charset=utf-8"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "svg": "image/svg+xml"
        case "pdf": "application/pdf"
        default: "application/octet-stream"
        }
    }
}
