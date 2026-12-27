import Foundation

protocol WorkspaceFileIndexFetching: Sendable {
    /// The listing with its version, or `.notModified` when `holding` is current.
    func fetchFileIndex(
        workspaceId: String,
        worktreeId: String?,
        sessionId: String?,
        holding: FileVersion?
    ) async throws -> VersionedRead<FileIndexResponse>
}

struct FileIndexStoreEnvironment: Sendable {
    let loadCachedFileIndex: @Sendable (_ workspaceId: String) async -> [String]?
    let cacheFileIndex: @Sendable (_ paths: [String], _ workspaceId: String) async -> Void
    let logDebug: @Sendable (_ message: String) -> Void
    let logWarning: @Sendable (_ message: String) -> Void

    init(
        loadCachedFileIndex: @escaping @Sendable (_ workspaceId: String) async -> [String]? = { _ in nil },
        cacheFileIndex: @escaping @Sendable (_ paths: [String], _ workspaceId: String) async -> Void = { _, _ in },
        logDebug: @escaping @Sendable (_ message: String) -> Void = { _ in },
        logWarning: @escaping @Sendable (_ message: String) -> Void = { _ in }
    ) {
        self.loadCachedFileIndex = loadCachedFileIndex
        self.cacheFileIndex = cacheFileIndex
        self.logDebug = logDebug
        self.logWarning = logWarning
    }

    static let none = FileIndexStoreEnvironment()
}

/// Shared workspace file index for local fuzzy search.
///
/// Used by both `@file` autocomplete in the composer and the file browser.
/// Loads the index from the `/paths` API and keeps it with its version. Each
/// `ensureLoaded` (a chat, the browser, or a quick session appearing) asks the
/// server again holding that version, so an unchanged index answers `304` and
/// a changed one replaces the list, whatever changed the files. A `git_status`
/// push or workspace event also marks it dirty. The server's own index is at
/// most 30 seconds old (`workspace-files.ts`).
@MainActor @Observable
final class FileIndexStore {
    private let environment: FileIndexStoreEnvironment

    /// Cached file paths for the current workspace. Nil until first load.
    private(set) var paths: [String]?

    /// Precomputed `@file` ranking index for `paths`. Built once per load.
    /// UI-framework-free; C1 can read this and call `ranked`.
    @ObservationIgnored private(set) var suggestionIndex: FileSuggestionIndex?

    /// Ranking owner with incremental narrowing. Replaced on every index load.
    @ObservationIgnored private(set) var suggestionRanker: FileSuggestionRanker?

    /// Fired on the main actor after a ranker is installed so hosts can replay a
    /// pending `@file` query without each view observing the store.
    @ObservationIgnored var onSuggestionRankerInstalled: (() -> Void)?

    /// True while the initial fetch is in-flight.
    private(set) var isLoading = false
    /// A read of the shown index is in flight.
    @ObservationIgnored private var isRevalidating = false

    /// The workspace ID this store is tracking.
    private(set) var workspaceId: String?

    /// The optional worktree ID this store is tracking.
    private(set) var worktreeId: String?

    /// The optional chat session this store is tracking.
    private(set) var sessionId: String?

    private var loadTask: Task<Void, Never>?
    private var dirty = false
    /// The version of `paths` as the server last named it.
    private var version: FileVersion?

    init(environment: FileIndexStoreEnvironment = .none) {
        self.environment = environment
    }

    // MARK: - Public API

    /// Ensure the file index is loaded for a workspace, and ask whether it
    /// changed: the list shown stays until a changed one arrives. A read
    /// already in flight for the same index is the answer to this call too.
    func ensureLoaded(
        workspaceId: String,
        worktreeId: String? = nil,
        sessionId: String? = nil,
        apiClient: any WorkspaceFileIndexFetching
    ) {
        let normalizedWorktreeId = normalizeWorktreeId(worktreeId)
        let normalizedSessionId = normalizeWorktreeId(sessionId)
        let sameIndex = self.workspaceId == workspaceId
            && self.worktreeId == normalizedWorktreeId
            && self.sessionId == normalizedSessionId
        if sameIndex, isLoading || isRevalidating, !dirty {
            return
        }

        if !sameIndex {
            paths = nil
            suggestionIndex = nil
            suggestionRanker = nil
            version = nil
        }
        self.workspaceId = workspaceId
        self.worktreeId = normalizedWorktreeId
        self.sessionId = normalizedSessionId
        load(
            workspaceId: workspaceId,
            worktreeId: normalizedWorktreeId,
            sessionId: normalizedSessionId,
            apiClient: apiClient
        )
    }

    /// Mark the index as dirty. Next `ensureLoaded` call will re-fetch.
    /// Called when `git_status` push arrives (files changed on disk).
    func invalidate() {
        dirty = true
    }

    /// Mark the current workspace index dirty when the global app event stream
    /// reports a workspace mutation.
    func invalidate(workspaceId: String) {
        guard workspaceId == self.workspaceId else { return }
        invalidate()
    }

    // MARK: - Testing

    // periphery:ignore - used by tests via @testable import
    /// Set paths directly for unit tests. Not for production use.
    func setPathsForTesting(_ paths: [String]) {
        // Test fixtures are small; production loads always pass a prebuilt index.
        applyPaths(paths, index: FileSuggestionIndex(paths: paths))
        self.dirty = false
    }

    // MARK: - Internals

    private func load(
        workspaceId: String,
        worktreeId: String?,
        sessionId: String?,
        apiClient: any WorkspaceFileIndexFetching
    ) {
        loadTask?.cancel()
        dirty = false
        let key = cacheKey(workspaceId: workspaceId, worktreeId: worktreeId, sessionId: sessionId)

        // Show disk-cached index immediately while fetching fresh
        if paths == nil {
            Task { [weak self] in
                guard let self else { return }
                if let cached = await self.environment.loadCachedFileIndex(key) {
                    let index = await Task.detached(priority: .userInitiated) {
                        FileSuggestionIndex(paths: cached)
                    }.value
                    if self.workspaceId == workspaceId,
                       self.worktreeId == worktreeId,
                       self.sessionId == sessionId,
                       self.paths == nil {
                        self.applyPaths(cached, index: index)
                        self.isLoading = false
                        self.environment.logDebug("File index loaded from cache: \(cached.count) paths")
                    }
                }
            }
        }

        isLoading = paths == nil
        // Only a list on screen is worth a `304`; a disk copy still loading is not it.
        let held = paths == nil ? nil : version
        isRevalidating = true

        loadTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.isRevalidating = false } }
            do {
                let read = try await apiClient.fetchFileIndex(
                    workspaceId: workspaceId,
                    worktreeId: worktreeId,
                    sessionId: sessionId,
                    holding: held
                )
                guard let self,
                      !Task.isCancelled,
                      self.workspaceId == workspaceId,
                      self.worktreeId == worktreeId,
                      self.sessionId == sessionId
                else { return }
                guard case .modified(let response, let version) = read else {
                    self.isLoading = false
                    return
                }
                self.version = version
                let index = await Task.detached(priority: .userInitiated) {
                    FileSuggestionIndex(paths: response.paths)
                }.value
                guard !Task.isCancelled,
                      self.workspaceId == workspaceId,
                      self.worktreeId == worktreeId,
                      self.sessionId == sessionId
                else { return }
                self.applyPaths(response.paths, index: index)
                self.isLoading = false
                // Persist to disk for next app launch.
                await self.environment.cacheFileIndex(response.paths, key)
                self.environment.logDebug("File index loaded: \(response.paths.count) paths for workspace \(workspaceId)")
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.workspaceId == workspaceId,
                      self.worktreeId == worktreeId,
                      self.sessionId == sessionId
                else { return }
                if self.paths == nil {
                    self.applyPaths([], index: FileSuggestionIndex(paths: []))
                }
                self.isLoading = false
                self.environment.logWarning("Failed to load file index: \(error.localizedDescription)")
            }
        }
    }

    private func applyPaths(_ paths: [String], index: FileSuggestionIndex) {
        self.paths = paths
        self.suggestionIndex = index
        self.suggestionRanker = FileSuggestionRanker(index: index)
        onSuggestionRankerInstalled?()
    }

    private func normalizeWorktreeId(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func cacheKey(workspaceId: String, worktreeId: String?, sessionId: String?) -> String {
        var key = workspaceId
        if let worktreeId { key += ":\(worktreeId)" }
        if let sessionId { key += ":session:\(sessionId)" }
        return key
    }
}
