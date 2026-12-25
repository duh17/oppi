import Foundation

struct SessionStoreSyncToken: Equatable, Sendable {
    fileprivate let key: String
    fileprivate let generation: UInt64
}

/// Device-local home for each server's `SessionSeenLedger`. Without it, every
/// relaunch (iOS ends background apps often) reset the baseline and turned each
/// unopened Done back to Idle.
struct SessionSeenLedgerStorage {
    /// Watermarks older than this expire, keeping the stored ledger small.
    static let retention: TimeInterval = 30 * 24 * 60 * 60

    let defaults: UserDefaults

    private func key(_ serverId: String) -> String {
        "\(AppIdentifiers.subsystem).sessionSeen.\(serverId)"
    }

    func load(serverId: String) -> SessionSeenLedger? {
        guard let data = defaults.data(forKey: key(serverId)) else { return nil }
        return try? JSONDecoder().decode(SessionSeenLedger.self, from: data)
    }

    func save(_ ledger: SessionSeenLedger, serverId: String, now: Date = Date()) {
        var stored = ledger
        stored.expire(before: now.addingTimeInterval(-Self.retention))
        defaults.set(try? JSONEncoder().encode(stored), forKey: key(serverId))
    }

    func remove(serverId: String) {
        defaults.removeObject(forKey: key(serverId))
    }
}

/// Observable store for session list and active session state.
///
/// Internally partitioned by server ID — each server's sessions are stored
/// separately, preventing data contamination across servers. The `sessions`
/// computed property delegates to the active server's partition, keeping the
/// external API unchanged.
///
/// Scoped to prevent re-renders from unrelated state changes.
@MainActor @Observable
final class SessionStore {
    // ── Per-server backing storage ──

    /// Sessions keyed by server ID. All mutations go through the active partition.
    private var serverSessions: [String: [Session]] = [:]

    /// Cold workspace/session-list projection keyed by server ID.
    ///
    /// Views that render session lists should read this projection instead of
    /// the full session backing store. That keeps list invalidation tied to
    /// list-relevant session updates, and gives hot timeline state a place to
    /// evolve without accidentally waking every workspace row.
    private var serverListProjectionSessions: [String: [Session]] = [:]

    /// Attention counts supplied by cold session-list HTTP snapshots.
    ///
    /// This is intentionally separate from `AskRequestStore`: workspace-home
    /// previews only need badges, while focused chat/detail views need the full
    /// request payloads from the live or attention snapshot paths.
    private var serverListAttentionCounts: [String: [String: SessionSummaryAttentionCounts]] = [:]

    /// Which server's sessions are currently active. Set by ConnectionCoordinator
    /// when switching servers.
    private(set) var activeServerId: String?

    /// The session the user opened last. Opening a session's chat marks it seen.
    var activeSessionId: String? {
        didSet {
            if let activeSessionId {
                markSeen(sessionId: activeSessionId)
            }
        }
    }

    /// The session whose chat is open on this device right now.
    private(set) var viewingSessionId: String?

    /// Sessions deleted locally or confirmed deleted by the server, and workspaces deleted here, by id.
    ///
    /// For a short while the tombstone holds, so older in-flight snapshots or summary
    /// events cannot resurrect a just-deleted row in the workspace list. What the
    /// server gives in answer to a later request ends it (`isNewerThanDeletion`).
    private var serverDeletedSessionTombstones: [String: [String: Date]] = [:]
    private static let deletedSessionTombstoneTTL: TimeInterval = 600

    /// When this device last saw each session, per server. Status surfaces show a done or
    /// error outcome only while it is newer than this (see `SessionStatusKind`).
    private var serverSeenLedgers: [String: SessionSeenLedger] = [:]

    /// Outcomes that began before this server's ledger first existed count as seen, so
    /// the first launch does not paint every earlier run Done.
    private let seenBaseline = Date()

    /// Persists seen ledgers across launches; nil keeps them in memory (tests, previews).
    @ObservationIgnored private let seenStorage: SessionSeenLedgerStorage?

    /// Called with this server's id whenever the user sees sessions: opening or leaving a
    /// chat, or opening a thread.
    @ObservationIgnored var onMarkSeen: (@MainActor (_ serverId: String, _ sessionIds: [String]) -> Void)?

    init(seenStorage: SessionSeenLedgerStorage? = nil) {
        self.seenStorage = seenStorage
    }

    // ── Per-server freshness tracking ──

    private var serverLastSyncAt: [String: Date] = [:]
    private var serverIsSyncing: [String: Bool] = [:]
    private var serverSyncFailed: [String: Bool] = [:]
    private var serverSyncGeneration: [String: UInt64] = [:]

    // ── Public API: delegates to active server ──

    private var activeServerKey: String { activeServerId ?? "" }

    /// Sessions for the currently active server.
    var sessions: [Session] {
        get { serverSessions[activeServerKey] ?? [] }
        set { replaceActiveSessions(newValue) }
    }

    /// Cold list projection for the currently active server.
    ///
    /// Workspace lists, quick-session active rows, and workspace badges should
    /// consume this instead of `sessions` so future full-session hot fields can
    /// change without causing list recomputation.
    var listProjectionSessions: [Session] {
        serverListProjectionSessions[activeServerKey] ?? []
    }

    func listProjectionSessions(workspaceId: String) -> [Session] {
        listProjectionSessions.filter { $0.workspaceId == workspaceId }
    }

    func listAttentionCounts(for sessionId: String) -> SessionSummaryAttentionCounts {
        serverListAttentionCounts[activeServerKey]?[sessionId] ?? .none
    }

    func listPendingAskCount(for sessionId: String) -> Int {
        listAttentionCounts(for: sessionId).pendingAskCount
    }

    /// Current active session (convenience).
    var activeSession: Session? {
        sessions.first { $0.id == activeSessionId }
    }

    func session(id: String) -> Session? {
        sessions.first { $0.id == id }
    }

    func workspaceId(for sessionId: String) -> String? {
        session(id: sessionId)?.workspaceId
    }

    func routeScope(for sessionId: String) -> SessionRouteScope? {
        session(id: sessionId)?.routeScope
    }

    // ── Cross-server queries ──

    /// Sessions for a specific server (regardless of which is active).
    func sessions(forServer serverId: String) -> [Session] {
        serverSessions[serverId] ?? []
    }

    // periphery:ignore - used by SessionStoreTests via @testable import
    /// All sessions across all servers, ordered by last activity.
    var allSessions: [Session] {
        serverSessions.values.flatMap { $0 }.sorted { $0.lastActivity > $1.lastActivity }
    }

    // periphery:ignore - used by SessionStoreTests via @testable import
    /// Look up a session by ID across ALL servers.
    /// Returns the session and its server ID, or nil.
    func findSession(id: String) -> (session: Session, serverId: String)? {
        for (serverId, sessions) in serverSessions {
            if let session = sessions.first(where: { $0.id == id }) {
                return (session, serverId)
            }
        }
        return nil
    }

    // ── Server switching ──

    /// Switch the active server partition. Called by ConnectionCoordinator.
    func switchServer(to serverId: String) {
        guard serverId != activeServerId else { return }
        activeServerId = serverId
        // Initialize partition if needed
        if serverSessions[serverId] == nil {
            serverSessions[serverId] = []
        }
        if serverSeenLedgers[serverId] == nil, let seenStorage {
            if let stored = seenStorage.load(serverId: serverId) {
                serverSeenLedgers[serverId] = stored
            } else {
                // Store the baseline now, so later launches keep this device's first-seen line.
                let ledger = SessionSeenLedger(baseline: seenBaseline)
                serverSeenLedgers[serverId] = ledger
                seenStorage.save(ledger, serverId: serverId)
            }
        }
        if serverListProjectionSessions[serverId] == nil {
            serverListProjectionSessions[serverId] = []
        }
    }

    /// Remove all data for a server (on unpair).
    func removeServer(_ serverId: String) {
        serverSessions.removeValue(forKey: serverId)
        serverListProjectionSessions.removeValue(forKey: serverId)
        serverListAttentionCounts.removeValue(forKey: serverId)
        serverDeletedSessionTombstones.removeValue(forKey: serverId)
        serverSeenLedgers.removeValue(forKey: serverId)
        serverLastSyncAt.removeValue(forKey: serverId)
        serverIsSyncing.removeValue(forKey: serverId)
        serverSyncFailed.removeValue(forKey: serverId)
        serverSyncGeneration.removeValue(forKey: serverId)
        if activeServerId == serverId {
            activeServerId = nil
        }
    }

    // ── Seen (per device) ──

    /// When this device last saw the session. A session whose chat is open is being seen right now.
    func seenAt(for sessionId: String) -> Date {
        if sessionId == viewingSessionId { return .distantFuture }
        return seenLedger(for: activeServerKey).seenAt(for: sessionId)
    }

    /// The chat for `sessionId` opened (`nil`: the open chat closed). Leaving marks the session
    /// seen, so a result that arrived while the user watched never shows as unseen.
    func setViewingSession(_ sessionId: String?) {
        guard sessionId != viewingSessionId else { return }
        if let previous = viewingSessionId { markSeen(sessionId: previous) }
        viewingSessionId = sessionId
        if let sessionId { markSeen(sessionId: sessionId) }
    }

    /// Mark a session seen: opening its chat, leaving it, or opening its thread.
    func markSeen(sessionId: String) {
        markSeen(sessionIds: [sessionId])
    }

    func markSeen(sessionIds: some Sequence<String>) {
        let sessionIds = Array(sessionIds)
        if let activeServerId, !sessionIds.isEmpty { onMarkSeen?(activeServerId, sessionIds) }
        let key = activeServerKey
        var ledger = seenLedger(for: key)
        let now = Date()
        for sessionId in sessionIds {
            // The program status clock is the server's; never mark earlier than the
            // outcome being seen, whatever this device's clock says.
            let outcomeAt = session(id: sessionId).map { session in
                [session.programStatus?.since, session.lastAgentReplyAt, session.lastActivity]
                    .compactMap { $0 }.max() ?? now
            } ?? now
            ledger.markSeen(sessionId, at: max(now, outcomeAt))
        }
        guard ledger != serverSeenLedgers[key] else { return }
        serverSeenLedgers[key] = ledger
        if let activeServerId { seenStorage?.save(ledger, serverId: activeServerId) }
    }

    private func seenLedger(for key: String) -> SessionSeenLedger {
        serverSeenLedgers[key] ?? SessionSeenLedger(baseline: seenBaseline)
    }

    // ── App icon badge ──

    /// Sessions on this server that need the user (`SessionBadge`), by the same status every
    /// session row shows. A session counts while it is blocked; answering, approving, or
    /// cancelling is what clears it, not opening or reading it.
    var sessionIdsNeedingYou: Set<String> {
        Set(sessions.lazy.filter { session in
            SessionStatusKind.resolve(
                session: session,
                pendingAskCount: self.listPendingAskCount(for: session.id),
                seenAt: self.seenAt(for: session.id)
            ).isBlocked
        }.map(\.id))
    }

    // ── Freshness (delegates to active server) ──

    private var freshnessKey: String { activeServerKey }

    var lastSuccessfulSyncAt: Date? {
        get { serverLastSyncAt[freshnessKey] }
        set { serverLastSyncAt[freshnessKey] = newValue }
    }

    var isSyncing: Bool {
        get { serverIsSyncing[freshnessKey] ?? false }
        set { serverIsSyncing[freshnessKey] = newValue }
    }

    var lastSyncFailed: Bool {
        get { serverSyncFailed[freshnessKey] ?? false }
        set { serverSyncFailed[freshnessKey] = newValue }
    }

    func markSyncStarted() {
        isSyncing = true
    }

    func beginSync() -> SessionStoreSyncToken {
        let key = freshnessKey
        let generation = (serverSyncGeneration[key] ?? 0) &+ 1
        serverSyncGeneration[key] = generation
        serverIsSyncing[key] = true
        return SessionStoreSyncToken(key: key, generation: generation)
    }

    func finishSyncIfOwned(_ token: SessionStoreSyncToken) {
        guard serverSyncGeneration[token.key] == token.generation else { return }
        serverIsSyncing[token.key] = false
    }

    @discardableResult
    func markSyncSucceeded(
        ifOwned token: SessionStoreSyncToken,
        at date: Date = Date()
    ) -> Bool {
        guard serverSyncGeneration[token.key] == token.generation else { return false }
        serverIsSyncing[token.key] = false
        serverSyncFailed[token.key] = false
        serverLastSyncAt[token.key] = date
        return true
    }

    func markSyncSucceeded(at date: Date = Date()) {
        isSyncing = false
        lastSyncFailed = false
        lastSuccessfulSyncAt = date
    }

    @discardableResult
    func markSyncFailed(ifOwned token: SessionStoreSyncToken) -> Bool {
        guard serverSyncGeneration[token.key] == token.generation else { return false }
        serverIsSyncing[token.key] = false
        serverSyncFailed[token.key] = true
        return true
    }

    func markSyncFailed() {
        isSyncing = false
        lastSyncFailed = true
    }

    // ── Mutations (operate on active server partition) ──

    /// Insert or update a session from server data.
    ///
    /// Returns true only when the backing array was actually mutated.
    @discardableResult
    func upsert(_ session: Session) -> Bool {
        upsertMerged([session])
    }

    /// Cache a session for direct navigation without broadening the cold list projection.
    ///
    /// Archive rows need enough full-session context for `ChatViewController` resolution, but
    /// opening an old row must not make it appear in the hot workspace list.
    /// `askedAt`: when the server was asked for this row, if it came with an answer (a search hit).
    @discardableResult
    func cacheSessionForNavigation(_ session: Session, askedAt: Date? = nil) -> Bool {
        if let askedAt { _ = isNewerThanDeletion(session, askedAt: askedAt) }
        var list = sessions
        guard merge(session, into: &list) else { return false }
        serverSessions[activeServerKey] = list

        if var projection = serverListProjectionSessions[activeServerKey],
           projection.contains(where: { $0.id == session.id }) {
            _ = merge(session, into: &projection)
            projection.removeAll { $0.id == session.id && $0.isUnlisted }
            serverListProjectionSessions[activeServerKey] = projection
        }

        return true
    }

    /// Keep the record the server gave in answer to a request made at `askedAt`. One of a session
    /// deleted before that is read from an archive: it stands for its chat, and the lists take it
    /// back only when the server lists it. False when the session was deleted since: nothing is kept.
    func upsertFetched(_ session: Session, askedAt: Date) -> Bool {
        guard isDeleted(session) else {
            upsert(session)
            return true
        }
        guard isNewerThanDeletion(session, askedAt: askedAt) else { return false }
        cacheSessionForNavigation(session)
        return true
    }

    /// Insert or update several sessions as a single store mutation.
    ///
    /// Use for REST list refreshes so cold list projections are invalidated once
    /// per response instead of once per returned session.
    @discardableResult
    func upsertMany(_ incoming: [Session]) -> Bool {
        upsertMerged(incoming)
    }

    /// Apply the cold-lane session list projection from the stream.
    ///
    /// This follows the same merge/no-op semantics as full `Session` upserts,
    /// but keeps protocol intent explicit: workspace list updates should come
    /// from summaries, not timeline-frequency live events.
    @discardableResult
    func applySummary(_ summary: SessionSummary) -> Bool {
        let didMutateSession = upsertMerged(
            [summary.session],
            preserveNewerLifecycle: true,
            preserveRicherChangeStats: true
        )
        let didMutateAttention = applyListAttentionCounts(from: [summary])
        return didMutateSession || didMutateAttention
    }

    /// Insert or update several session summaries as a single store mutation.
    @discardableResult
    func upsertManySummaries(_ summaries: [SessionSummary]) -> Bool {
        let didMutateSessions = upsertMerged(
            summaries.map(\.session),
            preserveNewerLifecycle: true,
            preserveRicherChangeStats: true
        )
        let didMutateAttention = applyListAttentionCounts(from: summaries)
        return didMutateSessions || didMutateAttention
    }

    /// Apply the authoritative recent workspace snapshot used by workspace detail.
    ///
    /// Anything missing from this hot recent lane should fall out of the active
    /// workspace partition unless it is a likely optimistic local row or an
    /// ancestor needed for visible tree structure. `requestStartedAt` protects
    /// optimistic local creates from older in-flight refreshes.
    ///
    /// The server answers one worktree's sessions (`worktreeId`), so only that
    /// worktree's rows may fall out. A thread's children run in their own
    /// worktrees; evicting them on every poll emptied the thread's live rows and
    /// the sidebar's working count until each child's next summary re-added it.
    @discardableResult
    func applyWorkspaceRecentSnapshot(
        workspaceId: String,
        worktreeId: String,
        summaries incomingSummaries: [SessionSummary],
        requestStartedAt: Date = Date(),
        preserveRecentWindow: TimeInterval = 180
    ) -> Bool {
        applyRecentWorkspaceSummaries(
            workspaceIds: Set([workspaceId]),
            worktreeId: worktreeId,
            summaries: incomingSummaries,
            requestStartedAt: requestStartedAt,
            preserveRecentWindow: preserveRecentWindow
        )
    }

    /// Apply the authoritative recent workspace snapshot used by workspace detail.
    ///
    /// The detail refresh owns the focused workspace's hot backing partition, so
    /// missing rows can leave both the full store and list projection. A
    /// `worktreeId` narrows what the snapshot owns to that worktree's rows; nil
    /// means the snapshot covers every worktree of the workspaces.
    @discardableResult
    func applyRecentWorkspaceSummaries(
        workspaceIds: Set<String>,
        worktreeId: String? = nil,
        summaries incomingSummaries: [SessionSummary],
        requestStartedAt: Date = Date(),
        preserveRecentWindow: TimeInterval = 180
    ) -> Bool {
        let targetWorkspaceIds = workspaceIds.filter { !$0.isEmpty }
        guard !targetWorkspaceIds.isEmpty else { return upsertManySummaries(incomingSummaries) }

        let key = activeServerKey
        let currentBacking = sessions
        let incomingForWorkspaces = normalizedRecentWorkspaceSessions(
            targetWorkspaceIds: targetWorkspaceIds,
            summaries: incomingSummaries,
            requestStartedAt: requestStartedAt
        )
        let nextBacking = recentWorkspaceSnapshot(
            current: currentBacking,
            targetWorkspaceIds: targetWorkspaceIds,
            targetWorktreeId: worktreeId,
            incomingForWorkspaces: incomingForWorkspaces,
            requestStartedAt: requestStartedAt,
            preserveRecentWindow: preserveRecentWindow,
            keepUntargetedRows: true
        )
        let currentProjection = listProjectionSessions
        let nextProjection = recentWorkspaceSnapshot(
            current: currentProjection,
            targetWorkspaceIds: targetWorkspaceIds,
            targetWorktreeId: worktreeId,
            incomingForWorkspaces: incomingForWorkspaces,
            requestStartedAt: requestStartedAt,
            preserveRecentWindow: preserveRecentWindow,
            keepUntargetedRows: true
        )
        let didMutateAttention = applyListAttentionCounts(
            from: incomingSummaries,
            replacingWorkspaceIds: targetWorkspaceIds,
            worktreeId: worktreeId
        )
        let didMutateBacking = nextBacking != currentBacking
        let didMutateProjection = listProjectionChanged(from: currentProjection, to: nextProjection)
        guard didMutateBacking || didMutateProjection else { return didMutateAttention }

        if didMutateBacking {
            let nextIds = Set(nextBacking.map(\.id))
            let removedIds = Set(currentBacking.map(\.id)).subtracting(nextIds)
            // Leaving the hot list is not a delete. The seen watermark stays, so a
            // completion from this launch does not turn green again when the row returns.
            if let activeSessionId, removedIds.contains(activeSessionId) {
                self.activeSessionId = nil
            }
            serverSessions[key] = nextBacking
        }
        if didMutateProjection {
            serverListProjectionSessions[key] = nextProjection
        }
        pruneListAttentionCounts(key: key, keepingSessionIds: Set(nextProjection.map(\.id)))
        return true
    }

    /// Apply the authoritative recent workspace snapshot used by workspace home.
    ///
    /// Home refreshes own the cold list projection, not every cached session in
    /// the backing store. Missing rows leave workspace lists, while direct
    /// navigation/cache-only sessions stay available for the active chat. The
    /// snapshot lists every session that is not stopped, so a working row it omits
    /// is gone (deleted or stopped while this device was not listening): it leaves
    /// the backing store too, where it would read Working for good.
    @discardableResult
    func applyRecentWorkspaceSummaryProjection(
        workspaceIds: Set<String>,
        summaries incomingSummaries: [SessionSummary],
        requestStartedAt: Date = Date(),
        preserveRecentWindow: TimeInterval = 180
    ) -> Bool {
        let targetWorkspaceIds = workspaceIds.filter { !$0.isEmpty }

        let incomingForWorkspaces = normalizedRecentWorkspaceSessions(
            targetWorkspaceIds: targetWorkspaceIds,
            summaries: incomingSummaries,
            requestStartedAt: requestStartedAt
        )
        let incomingIds = Set(incomingForWorkspaces.map(\.id))
        var backing = sessions
        let countBeforePrune = backing.count
        backing.removeAll { existing in
            isWorkingStatus(existing.status)
                && !incomingIds.contains(existing.id)
                && recentSnapshotCovers(existing, workspaceIds: targetWorkspaceIds, worktreeId: nil)
                && !shouldPreserveMissingWorkspaceRecentRow(
                    existing,
                    requestStartedAt: requestStartedAt,
                    preserveRecentWindow: preserveRecentWindow
                )
        }
        var didMutateBacking = backing.count != countBeforePrune
        for session in incomingForWorkspaces {
            didMutateBacking = merge(
                session,
                into: &backing,
                preserveNewerLifecycle: true,
                preserveRicherChangeStats: true
            ) || didMutateBacking
        }
        if didMutateBacking {
            serverSessions[activeServerKey] = backing
        }

        let currentProjection = listProjectionSessions
        var nextProjection = recentWorkspaceSnapshot(
            current: currentProjection,
            targetWorkspaceIds: targetWorkspaceIds,
            targetWorktreeId: nil,
            incomingForWorkspaces: incomingForWorkspaces,
            requestStartedAt: requestStartedAt,
            preserveRecentWindow: preserveRecentWindow,
            keepUntargetedRows: false
        )
        nextProjection.sort {
            if $0.lastActivity != $1.lastActivity { return $0.lastActivity > $1.lastActivity }
            return $0.id < $1.id
        }
        let didMutateAttention = applyListAttentionCounts(
            from: incomingSummaries,
            replacingWorkspaceIds: targetWorkspaceIds
        )

        if nextProjection != currentProjection {
            serverListProjectionSessions[activeServerKey] = nextProjection
        }

        let didPruneAttention = pruneListAttentionCounts(
            key: activeServerKey,
            keepingSessionIds: Set(nextProjection.map(\.id))
        )
        return didMutateBacking || didMutateAttention || didPruneAttention || nextProjection != currentProjection
    }

    private func normalizedRecentWorkspaceSessions(
        targetWorkspaceIds: Set<String>,
        summaries incomingSummaries: [SessionSummary],
        requestStartedAt: Date
    ) -> [Session] {
        let singleWorkspaceId = targetWorkspaceIds.count == 1 ? targetWorkspaceIds.first : nil
        return incomingSummaries.map(\.session).compactMap { session -> Session? in
            var normalized = session
            if normalized.workspaceId == nil, let singleWorkspaceId {
                normalized.workspaceId = singleWorkspaceId
            }
            guard isNewerThanDeletion(normalized, askedAt: requestStartedAt) else { return nil }
            guard let workspaceId = normalized.workspaceId,
                  targetWorkspaceIds.contains(workspaceId) else { return nil }
            return normalized
        }
    }

    /// Whether a recent snapshot of `workspaceIds` (one worktree's, when `worktreeId` is set) speaks for
    /// `session`: only a row it covers may fall out when it is missing, or lose its attention counts.
    private func recentSnapshotCovers(
        _ session: Session,
        workspaceIds: Set<String>,
        worktreeId: String?
    ) -> Bool {
        guard let workspaceId = session.workspaceId, workspaceIds.contains(workspaceId) else { return false }
        guard let worktreeId else { return true }
        return (session.worktreeId ?? WorkspaceWorktree.mainId) == worktreeId
    }

    private func recentWorkspaceSnapshot(
        current: [Session],
        targetWorkspaceIds: Set<String>,
        targetWorktreeId: String?,
        incomingForWorkspaces: [Session],
        requestStartedAt: Date,
        preserveRecentWindow: TimeInterval,
        keepUntargetedRows: Bool
    ) -> [Session] {
        var incomingById: [String: Session] = [:]
        var incomingOrder: [String] = []
        for session in incomingForWorkspaces {
            if incomingById[session.id] == nil {
                incomingOrder.append(session.id)
            }
            incomingById[session.id] = session
        }

        let incomingIds = Set(incomingById.keys)
        let currentById = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        var nextById: [String: Session] = [:]

        for existing in current {
            guard recentSnapshotCovers(existing, workspaceIds: targetWorkspaceIds, worktreeId: targetWorktreeId) else {
                if keepUntargetedRows {
                    nextById[existing.id] = existing
                }
                continue
            }

            if incomingIds.contains(existing.id) {
                continue
            }

            if shouldPreserveMissingWorkspaceRecentRow(
                existing,
                requestStartedAt: requestStartedAt,
                preserveRecentWindow: preserveRecentWindow
            ) {
                nextById[existing.id] = existing
            }
        }

        for incomingId in incomingOrder {
            guard let incomingSession = incomingById[incomingId] else { continue }
            if let existing = currentById[incomingSession.id] {
                var merged = mergeSummaryPreservingContext(
                    existing: existing,
                    incoming: incomingSession
                )
                if existing.lastActivity > incomingSession.lastActivity {
                    merged.status = existing.status
                    merged.currentTurnStartedAt = existing.currentTurnStartedAt
                    merged.lastActivity = existing.lastActivity
                }
                nextById[incomingSession.id] = merged
            } else {
                nextById[incomingSession.id] = incomingSession
            }
        }

        return nextById.values.sorted { lhs, rhs in
            if lhs.lastActivity != rhs.lastActivity { return lhs.lastActivity > rhs.lastActivity }
            return lhs.id < rhs.id
        }
    }

    @discardableResult
    private func applyListAttentionCounts(
        from summaries: [SessionSummary],
        replacingWorkspaceId workspaceId: String? = nil
    ) -> Bool {
        applyListAttentionCounts(
            from: summaries,
            replacingWorkspaceIds: workspaceId.map { Set([$0]) }
        )
    }

    private func applyListAttentionCounts(
        from summaries: [SessionSummary],
        replacingWorkspaceIds workspaceIds: Set<String>?,
        worktreeId: String? = nil
    ) -> Bool {
        let key = activeServerKey
        var counts = serverListAttentionCounts[key] ?? [:]
        let original = counts

        if let workspaceIds {
            for session in listProjectionSessions
            where recentSnapshotCovers(session, workspaceIds: workspaceIds, worktreeId: worktreeId) {
                counts.removeValue(forKey: session.id)
            }
        }

        for summary in summaries {
            guard !isDeletedSessionTombstoned(summary.id) else { continue }
            guard summary.hasPendingAskCount else { continue }
            let nextCounts = summary.attentionCounts
            if nextCounts.hasAttention {
                counts[summary.id] = nextCounts
            } else {
                counts.removeValue(forKey: summary.id)
            }
        }

        guard counts != original else { return false }
        if counts.isEmpty {
            serverListAttentionCounts.removeValue(forKey: key)
        } else {
            serverListAttentionCounts[key] = counts
        }
        return true
    }

    /// Merges `incoming` into the backing store and copies the rows that changed into the list
    /// projection, adding any it lacks. Only those: a row the projection left out (a home
    /// refresh, `cacheSessionForNavigation`) returns when its own update changes it, never with
    /// another session's, so a session deleted while this device was not listening stays off
    /// the lists.
    private func upsertMerged(
        _ incoming: [Session],
        preserveNewerLifecycle: Bool = false,
        preserveRicherChangeStats: Bool = false
    ) -> Bool {
        let key = activeServerKey
        var backing = serverSessions[key] ?? []
        var changedIds: Set<String> = []
        for session in incoming where merge(
            session,
            into: &backing,
            preserveNewerLifecycle: preserveNewerLifecycle,
            preserveRicherChangeStats: preserveRicherChangeStats
        ) {
            changedIds.insert(session.id)
        }
        guard !changedIds.isEmpty else { return false }
        serverSessions[key] = backing

        var projection = serverListProjectionSessions[key] ?? []
        var listChanged = false
        var added: [Session] = []
        for row in backing where changedIds.contains(row.id) {
            // Kept for its chat and its state; the server shows it inside its parent, not as a row.
            if row.isUnlisted {
                let count = projection.count
                projection.removeAll { $0.id == row.id }
                listChanged = listChanged || projection.count != count
            } else if let index = projection.firstIndex(where: { $0.id == row.id }) {
                listChanged = listChanged || SessionSummary(from: projection[index]) != SessionSummary(from: row)
                projection[index] = row
            } else {
                added.append(row)
            }
        }
        guard listChanged || !added.isEmpty else { return true }
        projection.insert(contentsOf: added, at: 0)
        serverListProjectionSessions[key] = projection
        return true
    }

    private func merge(
        _ session: Session,
        into list: inout [Session],
        preserveNewerLifecycle: Bool = false,
        preserveRicherChangeStats: Bool = false
    ) -> Bool {
        guard !isDeleted(session) else { return false }

        if let idx = list.firstIndex(where: { $0.id == session.id }) {
            var merged = preserveRicherChangeStats
                ? mergeSummaryPreservingContext(existing: list[idx], incoming: session)
                : mergePreservingContext(existing: list[idx], incoming: session)
            if preserveNewerLifecycle, list[idx].lastActivity > session.lastActivity {
                merged.status = list[idx].status
                merged.currentTurnStartedAt = list[idx].currentTurnStartedAt
                merged.lastActivity = list[idx].lastActivity
            }
            guard list[idx] != merged else { return false }
            list[idx] = merged
        } else {
            list.insert(session, at: 0)
        }
        return true
    }

    private func markDeletedSessionTombstone(_ sessionId: String, at date: Date = Date()) {
        let key = activeServerKey
        var tombstones = serverDeletedSessionTombstones[key] ?? [:]
        tombstones[sessionId] = date
        serverDeletedSessionTombstones[key] = tombstones
    }

    /// The server lists the session again (`session_created`): one brought back from an archive.
    func forgetDeletion(of sessionId: String) {
        serverDeletedSessionTombstones[activeServerKey]?[sessionId] = nil
    }

    /// Whether an answer to a request made at `askedAt` may bring `sessionId`: always, but for one asked
    /// before this device heard of its deletion. A later one ends the deletion.
    private func isNewerThanDeletion(_ sessionId: String, askedAt: Date) -> Bool {
        guard let deletedAt = serverDeletedSessionTombstones[activeServerKey]?[sessionId],
              isDeletedSessionTombstoned(sessionId) else { return true }
        guard askedAt > deletedAt else { return false }
        forgetDeletion(of: sessionId)
        return true
    }

    private func isDeletedSessionTombstoned(_ sessionId: String, now: Date = Date()) -> Bool {
        let key = activeServerKey
        guard let deletedAt = serverDeletedSessionTombstones[key]?[sessionId] else {
            return false
        }
        return now.timeIntervalSince(deletedAt) <= Self.deletedSessionTombstoneTTL
    }

    /// Whether `session` or its workspace is deleted.
    private func isDeleted(_ session: Session, now: Date = Date()) -> Bool {
        isDeletedSessionTombstoned(session.id, now: now)
            || session.workspaceId.map { isDeletedSessionTombstoned($0, now: now) } == true
    }

    /// `isNewerThanDeletion` for `session` and its workspace.
    private func isNewerThanDeletion(_ session: Session, askedAt: Date) -> Bool {
        [session.id, session.workspaceId].compactMap(\.self).allSatisfy { isNewerThanDeletion($0, askedAt: askedAt) }
    }

    /// Whether this device heard, after `askedAt`, that the session or workspace `id` was deleted. For a
    /// screen that keeps an answer from then: no time limit.
    func wasDeleted(_ id: String, after askedAt: Date) -> Bool {
        serverDeletedSessionTombstones[activeServerKey]?[id].map { $0 >= askedAt } == true
    }

    private func replaceActiveSessions(_ list: [Session]) {
        let key = activeServerKey
        serverSessions[key] = list
        serverListProjectionSessions[key] = list.filter { !$0.isUnlisted }
        pruneListAttentionCounts(key: key, keepingSessionIds: Set(list.map(\.id)))
    }

    @discardableResult
    private func pruneListAttentionCounts(key: String, keepingSessionIds ids: Set<String>) -> Bool {
        guard let current = serverListAttentionCounts[key] else { return false }
        let next = current.filter { ids.contains($0.key) }
        guard next != current else { return false }
        if next.isEmpty {
            serverListAttentionCounts.removeValue(forKey: key)
        } else {
            serverListAttentionCounts[key] = next
        }
        return true
    }

    private func listProjectionChanged(from current: [Session], to newSessions: [Session]) -> Bool {
        guard current.count == newSessions.count else { return true }
        let currentSummaries = current.map { SessionSummary(from: $0) }
        let newSummaries = newSessions.map { SessionSummary(from: $0) }
        return currentSummaries != newSummaries
    }

    private func shouldPreserveMissingWorkspaceRecentRow(
        _ session: Session,
        requestStartedAt: Date,
        preserveRecentWindow: TimeInterval
    ) -> Bool {
        if isRecentOptimisticLocal(
            session,
            requestStartedAt: requestStartedAt,
            preserveRecentWindow: preserveRecentWindow
        ) {
            return true
        }

        // Workspace recent snapshots are the hot navigation lane. Anything not
        // returned for that lane should fall out of the hot store so old
        // stopped history does not keep bloating workspace list rebuilds.
        return false
    }

    private func isRecentOptimisticLocal(
        _ session: Session,
        requestStartedAt: Date,
        preserveRecentWindow: TimeInterval
    ) -> Bool {
        if session.createdAt >= requestStartedAt { return true }
        return requestStartedAt.timeIntervalSince(session.createdAt) <= preserveRecentWindow
    }

    private func mergePreservingContext(existing: Session, incoming: Session) -> Session {
        var merged = incoming

        if let existingTokens = existing.contextTokens, existingTokens > 0 {
            if merged.contextTokens == nil || merged.contextTokens == 0 {
                merged.contextTokens = existingTokens
            }
        } else if merged.contextTokens == nil {
            merged.contextTokens = existing.contextTokens
        }

        if merged.contextWindow == nil {
            merged.contextWindow = existing.contextWindow
        }

        if merged.workspaceId == nil || merged.workspaceId?.isEmpty == true {
            merged.workspaceId = existing.workspaceId
        }
        if merged.workspaceName == nil || merged.workspaceName?.isEmpty == true {
            merged.workspaceName = existing.workspaceName
        }
        if merged.model == nil || merged.model?.isEmpty == true {
            merged.model = existing.model
        }
        // Launch parents are immutable; a sparse update must not detach a child.
        if merged.parentSessionId == nil {
            merged.parentSessionId = existing.parentSessionId
        }
        if existing.isUnlisted { merged.isUnlisted = true }
        if let incomingLaunch = merged.launch {
            merged.launch = SessionLaunchMetadata(
                agentId: incomingLaunch.agentId ?? existing.launch?.agentId,
                agentIcon: incomingLaunch.agentIcon ?? existing.launch?.agentIcon
            )
        } else {
            merged.launch = existing.launch
        }

        if merged.currentTurnStartedAt == nil,
           existing.currentTurnStartedAt != nil,
           isWorkingStatus(merged.status) {
            merged.currentTurnStartedAt = existing.currentTurnStartedAt
        }

        return merged
    }

    /// A summary is intentionally lower fidelity than focused-session state.
    /// Keep complete newer projections, but never invent identity between path
    /// spellings when a summary omits part of the changed-file sample.
    private func mergeSummaryPreservingContext(existing: Session, incoming: Session) -> Session {
        var merged = mergePreservingContext(existing: existing, incoming: incoming)
        merged.changeStats = mergeSummaryChangeStats(
            existing: existing.changeStats,
            incoming: incoming.changeStats
        )
        // Summaries are sparse and omit warnings. Keep focused-session bootstrap notices.
        if merged.warnings == nil || merged.warnings?.isEmpty == true {
            merged.warnings = existing.warnings
        }
        return merged
    }

    private func mergeSummaryChangeStats(
        existing: SessionChangeStats?,
        incoming: SessionChangeStats?
    ) -> SessionChangeStats? {
        guard let incoming else { return existing }
        guard let existing else { return incoming }

        // Change stats are snapshots. A lower mutation count is stale, so
        // retaining the whole existing snapshot avoids regressing paths,
        // counts, or overflow together.
        guard incoming.mutatingToolCalls >= existing.mutatingToolCalls else {
            return existing
        }

        let incomingPathsAreComplete =
            incoming.changedFilesOverflow == nil &&
            incoming.changedFiles.count >= incoming.filesChanged
        let changedFiles = incomingPathsAreComplete
            ? incoming.changedFiles
            : existing.changedFiles
        let filesChanged = incomingPathsAreComplete
            ? max(incoming.filesChanged, changedFiles.count)
            : max(existing.filesChanged, incoming.filesChanged, changedFiles.count)
        let compactionCount = max(existing.compactionCount ?? 0, incoming.compactionCount ?? 0)

        return SessionChangeStats(
            mutatingToolCalls: incoming.mutatingToolCalls,
            compactionCount: compactionCount > 0 ? compactionCount : nil,
            filesChanged: filesChanged,
            changedFiles: changedFiles,
            changedFilesOverflow: filesChanged > changedFiles.count
                ? filesChanged - changedFiles.count
                : nil
        )
    }

    private func isWorkingStatus(_ status: SessionStatus) -> Bool {
        switch status {
        case .starting, .busy, .stopping:
            return true
        case .ready, .stopped, .error, .unknown:
            return false
        }
    }

    /// Remove a session.
    func remove(id: String) {
        markDeletedSessionTombstone(id)

        let key = activeServerKey
        if var currentSessions = serverSessions[key] {
            let countBefore = currentSessions.count
            currentSessions.removeAll { $0.id == id }
            if currentSessions.count != countBefore {
                serverSessions[key] = currentSessions
            }
        }
        if var currentProjection = serverListProjectionSessions[key] {
            let countBefore = currentProjection.count
            currentProjection.removeAll { $0.id == id }
            if currentProjection.count != countBefore {
                serverListProjectionSessions[key] = currentProjection
            }
        }
        serverListAttentionCounts[key]?.removeValue(forKey: id)
        if serverListAttentionCounts[key]?.isEmpty == true {
            serverListAttentionCounts.removeValue(forKey: key)
        }
        serverSeenLedgers[key]?.forget(id)
        if let activeServerId, let ledger = serverSeenLedgers[key] {
            seenStorage?.save(ledger, serverId: activeServerId)
        }
        if activeSessionId == id {
            activeSessionId = nil
        }
    }

    /// Remove sessions belonging to deleted workspaces from both the backing
    /// store and the cold list projection. An answer asked for before brings back
    /// none of them, also not one this store never held.
    @discardableResult
    func removeSessions(inWorkspaceIds workspaceIds: Set<String>) -> Set<String> {
        let targetWorkspaceIds = workspaceIds.filter { !$0.isEmpty }
        guard !targetWorkspaceIds.isEmpty else { return [] }

        for id in targetWorkspaceIds { markDeletedSessionTombstone(id) }
        let key = activeServerKey
        let currentSessions = serverSessions[key] ?? []
        let currentProjection = serverListProjectionSessions[key] ?? []

        var removedIds: Set<String> = []
        for session in currentSessions where session.workspaceId.map(targetWorkspaceIds.contains) == true {
            removedIds.insert(session.id)
        }
        for session in currentProjection where session.workspaceId.map(targetWorkspaceIds.contains) == true {
            removedIds.insert(session.id)
        }
        guard !removedIds.isEmpty else { return [] }

        for id in removedIds {
            markDeletedSessionTombstone(id)
            serverListAttentionCounts[key]?.removeValue(forKey: id)
            serverSeenLedgers[key]?.forget(id)
        }
        if serverListAttentionCounts[key]?.isEmpty == true {
            serverListAttentionCounts.removeValue(forKey: key)
        }
        if let activeServerId, let ledger = serverSeenLedgers[key] {
            seenStorage?.save(ledger, serverId: activeServerId)
        }
        if let activeSessionId, removedIds.contains(activeSessionId) {
            self.activeSessionId = nil
        }

        let nextSessions = currentSessions.filter { !removedIds.contains($0.id) }
        if nextSessions.count != currentSessions.count {
            serverSessions[key] = nextSessions
        }
        let nextProjection = currentProjection.filter { !removedIds.contains($0.id) }
        if nextProjection.count != currentProjection.count {
            serverListProjectionSessions[key] = nextProjection
        }

        return removedIds
    }

    // periphery:ignore - used by StoreTests via @testable import
    /// Sort sessions by last activity (most recent first).
    func sort() {
        var list = sessions
        list.sort { $0.lastActivity > $1.lastActivity }
        sessions = list
    }

    /// Apply a full server snapshot while preserving likely in-flight locals.
    ///
    /// This avoids stale list responses (started before a local create) from
    /// making newly-created sessions disappear when the user re-enters lists.
    func applyServerSnapshot(_ snapshot: [Session], preserveRecentWindow: TimeInterval = 180) {
        let now = Date()
        let filteredSnapshot = snapshot.filter { !isDeleted($0, now: now) }
        let serverIds = Set(filteredSnapshot.map(\.id))
        let current = sessions

        let preservedLocals = current.filter { local in
            guard !serverIds.contains(local.id) else { return false }
            if local.status != .stopped { return true }
            return now.timeIntervalSince(local.createdAt) <= preserveRecentWindow
        }

        let currentById = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        var merged: [String: Session] = [:]
        for remote in filteredSnapshot {
            if let existing = currentById[remote.id] {
                merged[remote.id] = mergePreservingContext(existing: existing, incoming: remote)
            } else {
                merged[remote.id] = remote
            }
        }
        for local in preservedLocals {
            merged[local.id] = local
        }

        sessions = merged.values.sorted { $0.lastActivity > $1.lastActivity }
    }
}
