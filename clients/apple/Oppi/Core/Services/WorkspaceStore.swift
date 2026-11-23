import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "WorkspaceStore")

enum WorkspaceCatalogLoadFailure: Equatable, Sendable {
    case url(domain: String, code: Int)
    case http(status: Int)
    case invalidResponse
    case other

    init(error: Error) {
        if let apiError = error as? APIError {
            switch apiError {
            case .server(let status, _), .codedServer(let status, _, _):
                self = .http(status: status)
            case .invalidResponse:
                self = .invalidResponse
            }
            return
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            self = .url(domain: nsError.domain, code: nsError.code)
        } else {
            self = .other
        }
    }

    var telemetryMetadata: [String: String] {
        switch self {
        case .url(let domain, let code):
            return [
                "errorKind": "url",
                "errorDomain": domain,
                "errorCode": String(code),
                "urlErrorCode": String(code),
            ]
        case .http(let status):
            return [
                "errorKind": "http",
                "statusCode": String(status),
            ]
        case .invalidResponse:
            return ["errorKind": "invalid_response"]
        case .other:
            return ["errorKind": "other"]
        }
    }

    var logLabel: String {
        switch self {
        case .url(_, let code): "url_\(code)"
        case .http(let status): "http_\(status)"
        case .invalidResponse: "invalid_response"
        case .other: "other"
        }
    }
}

/// Applies a fetched workspace catalog over what the store already holds.
///
/// A catalog GET can start before a local write or delete and land after it.
/// The catalog decides which workspaces exist, but a stored row whose
/// `updatedAt` is the same or newer wins over the fetched copy, and a workspace
/// deleted here stays gone unless the catalog row is newer than the deleted one.
/// Without this, a late refresh restores an old sandbox config that the next
/// whole-config write would send back to the server.
enum WorkspaceCatalogMerge {
    static func apply(
        incoming: [Workspace],
        stored: [Workspace],
        deleted: [String: Date]
    ) -> [Workspace] {
        let storedById = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return incoming.compactMap { fetched in
            if let deletedAt = deleted[fetched.id], fetched.updatedAt <= deletedAt {
                return nil
            }
            if let local = storedById[fetched.id], local.updatedAt >= fetched.updatedAt {
                return local
            }
            return fetched
        }
    }
}

enum WorkspaceCatalogLoadOutcome: Equatable, Sendable {
    /// `removedWorkspaceIds`: workspaces the store held (fetched or cached)
    /// when the read began that this complete list no longer has, so the
    /// server deleted them.
    case success(workspaceCount: Int, skillCount: Int, removedWorkspaceIds: [String])
    case failure(WorkspaceCatalogLoadFailure)
    case superseded
}

/// Observable store for workspaces and the available skill pool.
///
/// Canonical source of truth is per-server storage (`workspacesByServer`,
/// `skillsByServer`). The `workspaces` / `skills` computed properties are
/// active-server convenience views over that same storage, so single- and
/// multi-server flows share one data path.
@MainActor @Observable
final class WorkspaceStore {
    // MARK: - Active server context

    /// Which server's catalog is exposed through `workspaces` / `skills`.
    private(set) var activeServerId: String?

    #if DEBUG
    /// Set the active server ID for preview/testing purposes.
    func setActiveServer(_ id: String) {
        activeServerId = id
    }
    #endif

    /// Tracks whether each server catalog has been loaded at least once.
    private var serverLoaded: [String: Bool] = [:]

    private var activeKey: String { activeServerId ?? "" }

    // MARK: - Canonical per-server storage

    /// Workspaces keyed by server ID (fingerprint).
    var workspacesByServer: [String: [Workspace]] = [:]

    /// Skills keyed by server ID (fingerprint).
    var skillsByServer: [String: [SkillInfo]] = [:]

    /// Visible workspace home summaries keyed by server ID then workspace ID.
    ///
    /// This map is what the UI reads after local live overlays are merged in.
    var workspaceSummariesByServer: [String: [String: WorkspaceListSummary]] = [:]

    /// Last server-provided workspace home summaries keyed by server ID.
    ///
    /// This stays as the authoritative server snapshot so local attention/error
    /// overlays can be recomputed without permanently mutating the base counts.
    private var storedWorkspaceSummariesByServer: [String: [String: WorkspaceListSummary]] = [:]

    /// Workspaces deleted on this device, keyed by server ID then workspace ID,
    /// with the deleted row's `updatedAt`. A catalog fetched before the delete
    /// must not bring them back.
    private var deletedWorkspacesByServer: [String: [String: Date]] = [:]

    /// Per-server sync freshness tracking.
    var serverFreshness: [String: ServerSyncState] = [:]
    private var serverSyncGeneration: [String: UInt64] = [:]

    /// Ordered server IDs reflecting display order.
    var serverOrder: [String] = []

    /// Test seam: inject isolated cache instance.
    var _cacheForTesting: TimelineCache?

    // MARK: - Active-server convenience API

    /// Active server workspaces.
    var workspaces: [Workspace] {
        get { workspacesByServer[activeKey] ?? [] }
        set { workspacesByServer[activeKey] = newValue }
    }

    /// Active server skills.
    var skills: [SkillInfo] {
        get { skillsByServer[activeKey] ?? [] }
        set { skillsByServer[activeKey] = newValue }
    }

    /// Active server workspace home summaries keyed by workspace ID.
    var workspaceSummaries: [String: WorkspaceListSummary] {
        get { workspaceSummariesByServer[activeKey] ?? [:] }
        set { workspaceSummariesByServer[activeKey] = newValue }
    }

    /// Active server's last server-provided workspace summaries.
    var storedWorkspaceSummaries: [String: WorkspaceListSummary] {
        storedWorkspaceSummariesByServer[activeKey] ?? [:]
    }

    /// Active server loaded state.
    var isLoaded: Bool {
        get { serverLoaded[activeKey] ?? false }
        set { serverLoaded[activeKey] = newValue }
    }

    /// Active server freshness.
    var lastSuccessfulSyncAt: Date? {
        get { serverFreshness[activeKey]?.lastSuccessfulSyncAt }
        set {
            mutateFreshness(for: activeKey) { state in
                state.lastSuccessfulSyncAt = newValue
            }
        }
    }

    /// Active server syncing flag.
    var isSyncing: Bool {
        get { serverFreshness[activeKey]?.isSyncing ?? false }
        set {
            mutateFreshness(for: activeKey) { state in
                state.isSyncing = newValue
            }
        }
    }

    /// Active server last-failure flag.
    var lastSyncFailed: Bool {
        get { serverFreshness[activeKey]?.lastSyncFailed ?? false }
        set {
            mutateFreshness(for: activeKey) { state in
                state.lastSyncFailed = newValue
            }
        }
    }

    // MARK: - Cross-server queries

    func workspaceSummaries(forServer serverId: String) -> [String: WorkspaceListSummary] {
        workspaceSummariesByServer[serverId] ?? [:]
    }

    // periphery:ignore - used by MultiServerStoreTests via @testable import
    func storedWorkspaceSummaries(forServer serverId: String) -> [String: WorkspaceListSummary] {
        storedWorkspaceSummariesByServer[serverId] ?? [:]
    }

    #if DEBUG
    // periphery:ignore - used by MultiServerStoreTests + ServerConnectionTests via @testable import
    func setStoredWorkspaceSummariesForTesting(
        _ summaries: [String: WorkspaceListSummary],
        serverId: String? = nil
    ) {
        let key = serverId ?? activeKey
        storedWorkspaceSummariesByServer[key] = summaries
    }
    #endif

    // MARK: - Server context

    /// Switch active-server compatibility view to a different server.
    func switchServer(to serverId: String) {
        guard serverId != activeServerId else { return }
        activeServerId = serverId

        if workspacesByServer[serverId] == nil {
            workspacesByServer[serverId] = []
        }
        if skillsByServer[serverId] == nil {
            skillsByServer[serverId] = []
        }
        if workspaceSummariesByServer[serverId] == nil {
            workspaceSummariesByServer[serverId] = [:]
        }
        if storedWorkspaceSummariesByServer[serverId] == nil {
            storedWorkspaceSummariesByServer[serverId] = [:]
        }
        if serverFreshness[serverId] == nil {
            serverFreshness[serverId] = ServerSyncState()
        }
        if serverLoaded[serverId] == nil {
            serverLoaded[serverId] = false
        }
    }

    // MARK: - Freshness (active server compatibility)

    // periphery:ignore - used by ServerConnectionTests via @testable import
    func markSyncSucceeded(at date: Date = Date()) {
        markSyncSucceeded(forServer: activeKey, at: date)
    }

    // periphery:ignore - used by ServerConnectionTests via @testable import
    func markSyncFailed() {
        markSyncFailed(forServer: activeKey)
    }

    // periphery:ignore - store freshness API surface; active-server convenience accessor
    func freshnessState(now: Date = Date(), staleAfter: TimeInterval = 300) -> FreshnessState {
        freshnessState(forServer: activeKey, now: now, staleAfter: staleAfter)
    }

    // MARK: - Freshness (per-server)

    /// Get freshness state for a specific server.
    func freshnessState(forServer serverId: String, now: Date = Date(), staleAfter: TimeInterval = 300) -> FreshnessState {
        guard let state = serverFreshness[serverId] else { return .offline }
        return state.freshnessState(now: now, staleAfter: staleAfter)
    }

    /// Get freshness label for a specific server.
    func freshnessLabel(forServer serverId: String, now: Date = Date()) -> String {
        guard let state = serverFreshness[serverId] else { return "Updated never" }
        return state.freshnessLabel(now: now)
    }

    // MARK: - Mutations

    // periphery:ignore - used by MultiServerStoreTests via @testable import
    /// Insert or update a workspace in the active-server partition.
    func upsert(_ workspace: Workspace) {
        upsert(workspace, serverId: activeKey)
    }

    /// Insert or update a workspace for a specific server.
    func upsert(_ workspace: Workspace, serverId: String) {
        var list = workspacesByServer[serverId] ?? []
        if let idx = list.firstIndex(where: { $0.id == workspace.id }) {
            list[idx] = workspace
        } else {
            list.append(workspace)
        }
        workspacesByServer[serverId] = list
    }

    /// Replace the compact Git state without disturbing live session overlays.
    /// A failed refresh passes nil only when the server authoritatively reports
    /// that the workspace is not a repository; transport failures keep stale data.
    func updateGitSummary(
        _ gitSummary: WorkspaceGitSummary?,
        workspaceId: String,
        serverId: String? = nil
    ) {
        let key = serverId ?? activeKey
        if var stored = storedWorkspaceSummariesByServer[key]?[workspaceId] {
            stored.gitSummary = gitSummary
            storedWorkspaceSummariesByServer[key]?[workspaceId] = stored
        }
        if var visible = workspaceSummariesByServer[key]?[workspaceId] {
            visible.gitSummary = gitSummary
            workspaceSummariesByServer[key]?[workspaceId] = visible
        }
    }

    // periphery:ignore - used by MultiServerStoreTests via @testable import
    /// Remove a workspace by ID from active-server partition.
    func remove(id: String) {
        remove(id: id, serverId: activeKey)
    }

    /// Remove a workspace by ID from a specific server.
    func remove(id: String, serverId: String) {
        if let deleted = workspacesByServer[serverId]?.first(where: { $0.id == id }) {
            deletedWorkspacesByServer[serverId, default: [:]][id] = deleted.updatedAt
        }
        workspacesByServer[serverId]?.removeAll { $0.id == id }
        workspaceSummariesByServer[serverId]?.removeValue(forKey: id)
        storedWorkspaceSummariesByServer[serverId]?.removeValue(forKey: id)
    }

    /// Remove all data for a server (on unpair).
    func removeServer(_ serverId: String) {
        workspacesByServer.removeValue(forKey: serverId)
        skillsByServer.removeValue(forKey: serverId)
        workspaceSummariesByServer.removeValue(forKey: serverId)
        storedWorkspaceSummariesByServer.removeValue(forKey: serverId)
        deletedWorkspacesByServer.removeValue(forKey: serverId)
        serverFreshness.removeValue(forKey: serverId)
        serverSyncGeneration.removeValue(forKey: serverId)
        serverLoaded.removeValue(forKey: serverId)
        serverOrder.removeAll { $0 == serverId }
        if activeServerId == serverId {
            activeServerId = nil
        }
    }

    // MARK: - Loading

    /// Load only cached workspaces + skills for a server (no network fetch).
    ///
    /// Used during app launch to populate the workspace list before revealing
    /// the UI. Returns `true` if any cached data was applied.
    @discardableResult
    func loadCachedCatalog(
        serverId: String,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) async -> Bool {
        let cache = _cacheForTesting ?? TimelineCache.shared
        guard serverLoaded[serverId] != true else { return false }

        if !serverOrder.contains(serverId) {
            serverOrder.append(serverId)
        }
        ensureFreshness(for: serverId)

        let cached = await loadCachedCatalog(serverId: serverId, cache: cache)
        guard !Task.isCancelled, isCurrent(), serverLoaded[serverId] != true else { return false }

        if let cws = cached.workspaces {
            workspacesByServer[serverId] = cws
        }
        if let csk = cached.skills {
            skillsByServer[serverId] = csk
        }

        let hasCachedData = (cached.workspaces?.isEmpty == false) || (cached.skills?.isEmpty == false)
        if hasCachedData {
            serverLoaded[serverId] = true
        }
        return hasCachedData
    }

    /// Load workspaces + skills for the active server.
    ///
    /// Uses cache immediately when first loading this server, then refreshes
    /// from network. Single- and multi-server paths share `loadServer`.
    /// The catalog is cached per server only, so a store with no active server
    /// (not yet bound, or its server was removed) loads nothing.
    @discardableResult
    func load(
        api: APIClient,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) async -> WorkspaceCatalogLoadOutcome {
        guard let serverId = activeServerId else { return .superseded }
        return await loadServer(serverId: serverId, api: api, isCurrent: isCurrent)
    }

    /// Load workspaces + skills for a specific server.
    @discardableResult
    func loadServer(
        serverId: String,
        api: APIClient,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) async -> WorkspaceCatalogLoadOutcome {
        let cache = _cacheForTesting ?? TimelineCache.shared

        if !serverOrder.contains(serverId) {
            serverOrder.append(serverId)
        }
        if serverLoaded[serverId] == nil {
            serverLoaded[serverId] = false
        }
        ensureFreshness(for: serverId)

        // Show cached data immediately on first load for this server, but never
        // let a superseded client publish the cache it was reading.
        if serverLoaded[serverId] != true {
            let cached = await loadCachedCatalog(serverId: serverId, cache: cache)
            guard !Task.isCancelled, isCurrent() else { return .superseded }

            if let cws = cached.workspaces {
                workspacesByServer[serverId] = cws
            }
            if let csk = cached.skills {
                skillsByServer[serverId] = csk
            }

            let hasCachedData = (cached.workspaces?.isEmpty == false) || (cached.skills?.isEmpty == false)
            if hasCachedData {
                serverLoaded[serverId] = true
            }
        }

        let syncToken = beginSync(forServer: serverId)
        defer { finishSyncIfOwned(forServer: serverId, token: syncToken) }
        guard !Task.isCancelled, isCurrent() else { return .superseded }

        // Only a workspace held before the request went out can be missing
        // from its answer: one this device creates meanwhile is newer than it.
        let idsBeforeFetch = workspacesByServer[serverId]?.map(\.id) ?? []
        async let fetchCatalog = api.listWorkspaceCatalog()
        async let fetchSkills = api.listSkills()

        do {
            let (catalog, sk) = try await (fetchCatalog, fetchSkills)
            guard !Task.isCancelled,
                  isCurrent(),
                  ownsSync(forServer: serverId, token: syncToken) else {
                return .superseded
            }

            let deleted = deletedWorkspacesByServer[serverId] ?? [:]
            let ws = WorkspaceCatalogMerge.apply(
                incoming: catalog.workspaces,
                stored: workspacesByServer[serverId] ?? [],
                deleted: deleted
            )
            let listedIds = Set(catalog.workspaces.map(\.id))
            let removedWorkspaceIds = idsBeforeFetch.filter { !listedIds.contains($0) }
            workspacesByServer[serverId] = ws
            // A marker is done once the server stops listing that workspace or
            // lists a newer row for it.
            let fetchedUpdatedAt = Dictionary(
                catalog.workspaces.map { ($0.id, $0.updatedAt) },
                uniquingKeysWith: { first, _ in first }
            )
            deletedWorkspacesByServer[serverId] = deleted.filter { id, deletedAt in
                guard let updatedAt = fetchedUpdatedAt[id] else { return false }
                return updatedAt <= deletedAt
            }
            skillsByServer[serverId] = sk
            if let responseSummaries = catalog.summaries {
                let mergedResponseSummaries = responseSummaries.map { response in
                    guard !response.hasGitSummarySnapshot,
                          let previousGitSummary = storedWorkspaceSummariesByServer[serverId]?[response.workspaceId]?.gitSummary else {
                        return response
                    }
                    var merged = response
                    merged.gitSummary = previousGitSummary
                    return merged
                }
                let summaries = Dictionary(
                    uniqueKeysWithValues: mergedResponseSummaries.map { ($0.workspaceId, $0) }
                )
                storedWorkspaceSummariesByServer[serverId] = summaries
                workspaceSummariesByServer[serverId] = summaries
            }
            serverLoaded[serverId] = true
            markSyncSucceeded(forServer: serverId)

            logger.info("Loaded \(ws.count) workspaces, \(sk.count) skills from server \(serverId.prefix(16), privacy: .public)")

            Task.detached {
                await cache.saveWorkspaces(ws, serverId: serverId)
                await cache.saveSkills(sk, serverId: serverId)
            }
            return .success(
                workspaceCount: ws.count,
                skillCount: sk.count,
                removedWorkspaceIds: removedWorkspaceIds
            )
        } catch {
            guard !Task.isCancelled,
                  isCurrent(),
                  ownsSync(forServer: serverId, token: syncToken) else {
                return .superseded
            }

            let failure = WorkspaceCatalogLoadFailure(error: error)
            markSyncFailed(forServer: serverId)
            logger.error(
                "Failed to load workspace catalog (\(failure.logLabel, privacy: .public))"
            )

            // Keep stale/cached data on error.
            if serverLoaded[serverId] != true {
                let hasCachedData = !(workspacesByServer[serverId] ?? []).isEmpty
                    || !(skillsByServer[serverId] ?? []).isEmpty
                if hasCachedData {
                    serverLoaded[serverId] = true
                }
            }
            return .failure(failure)
        }
    }

    // MARK: - Private helpers

    private struct CachedCatalog {
        var workspaces: [Workspace]?
        var skills: [SkillInfo]?
    }

    private func ensureFreshness(for serverId: String) {
        if serverFreshness[serverId] == nil {
            serverFreshness[serverId] = ServerSyncState()
        }
    }

    private func mutateFreshness(for serverId: String, _ mutate: (inout ServerSyncState) -> Void) {
        var state = serverFreshness[serverId] ?? ServerSyncState()
        mutate(&state)
        serverFreshness[serverId] = state
    }

    private func beginSync(forServer serverId: String) -> UInt64 {
        let generation = (serverSyncGeneration[serverId] ?? 0) &+ 1
        serverSyncGeneration[serverId] = generation
        markSyncStarted(forServer: serverId)
        return generation
    }

    private func finishSyncIfOwned(forServer serverId: String, token: UInt64) {
        guard ownsSync(forServer: serverId, token: token) else { return }
        mutateFreshness(for: serverId) { $0.isSyncing = false }
    }

    private func ownsSync(forServer serverId: String, token: UInt64) -> Bool {
        serverSyncGeneration[serverId] == token
    }

    private func markSyncStarted(forServer serverId: String) {
        mutateFreshness(for: serverId) { $0.markSyncStarted() }
    }

    private func markSyncSucceeded(forServer serverId: String, at date: Date = Date()) {
        mutateFreshness(for: serverId) { $0.markSyncSucceeded(at: date) }
    }

    private func markSyncFailed(forServer serverId: String) {
        mutateFreshness(for: serverId) { $0.markSyncFailed() }
    }

    private func loadCachedCatalog(
        serverId: String,
        cache: TimelineCache
    ) async -> CachedCatalog {
        async let ws = cache.loadWorkspaces(serverId: serverId)
        async let sk = cache.loadSkills(serverId: serverId)
        return await CachedCatalog(workspaces: ws, skills: sk)
    }
}
