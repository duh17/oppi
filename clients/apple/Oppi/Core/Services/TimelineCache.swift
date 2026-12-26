import Foundation
import os
private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "Cache")

/// Cached trace snapshot for a session.
struct CachedTrace: Codable, Sendable {
    let sessionId: String
    let eventCount: Int
    let lastEventId: String?
    let savedAt: Date
    let events: [TraceEvent]
    let page: TracePageMetadata?

    var isPartial: Bool {
        page?.hasOlder == true
    }
}

/// Aggregate cache telemetry for diagnostics.
struct TimelineCacheMetrics: Sendable {
    let rootPath: String
    let hits: Int
    let misses: Int
    let decodeFailures: Int
    let writes: Int
    let averageLoadMs: Int
}

/// Local disk cache for server responses.
///
/// Stores session traces, session lists, workspaces, skills, and skill details
/// under `Library/Caches/`, always inside one server's directory so removing a
/// server deletes everything cached for it. Session traces are plaintext JSON
/// copies of server history, so this cache is sandbox-private but intentionally
/// disposable.
///
/// All disk I/O runs on the actor's serial executor, off the main thread.
/// Decode failures return nil (cache miss), never crash.
actor TimelineCache {
    private struct CacheSchemaMarker: Codable, Equatable {
        let generation: Int
    }

    private static let currentSchemaGeneration = 3
    private static let schemaMarkerFilename = "timeline-cache-schema.json"

    static let shared = TimelineCache()

    private let fileManager: FileManager
    private let root: URL
    private let tracesDir: URL
    private let schemaMarkerURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let maxDiskBytes: Int64
    private let maxTraceAge: TimeInterval?
    private let now: @Sendable () -> Date

    /// Servers removed from this device. Their writes are dropped until a later
    /// pairing of the same id commits (`resumeServer(_:)`).
    private let removedServerIds = OSAllocatedUnfairLock(initialState: Set<String>())
    /// When this process dropped a session from a server's stored list, and the sessions whose trace is
    /// gone for good (`dropSessions`).
    private var droppedSessions: [String: [String: Date]] = [:]
    private var deletedTraces: [String: Set<String>] = [:]

    // Telemetry (best-effort, process-local)
    private var hitCount = 0
    private var missCount = 0
    private var decodeFailureCount = 0
    private var writeCount = 0
    private var totalLoadMs = 0
    private var loadSamples = 0

    init(
        rootURL: URL? = nil,
        fileManager: FileManager = .default,
        maxDiskBytes: Int64 = 256 * 1024 * 1024,
        maxTraceAge: TimeInterval? = 30 * 24 * 60 * 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileManager = fileManager

        let usesDefaultRoot = rootURL == nil
        let resolvedRoot = rootURL ?? Self.defaultRootURL(fileManager: fileManager)
        let resolvedTracesDir = resolvedRoot.appending(path: "traces", directoryHint: .isDirectory)
        let resolvedMaxDiskBytes = max(0, maxDiskBytes)
        root = resolvedRoot
        tracesDir = resolvedTracesDir
        schemaMarkerURL = resolvedRoot.appending(path: Self.schemaMarkerFilename)
        self.maxDiskBytes = resolvedMaxDiskBytes
        self.maxTraceAge = maxTraceAge
        self.now = now

        encoder = JSONEncoder()
        decoder = JSONDecoder()

        if usesDefaultRoot {
            Self.removeApplicationSupportCacheRoot(fileManager: fileManager)
        }
        Self.prepareRootForCurrentSchema(
            fileManager: fileManager,
            root: resolvedRoot,
            tracesDir: resolvedTracesDir,
            schemaMarkerURL: schemaMarkerURL,
            schemaMarker: Self.currentSchemaMarker
        )
        Self.removeUnscopedFiles(fileManager: fileManager, root: resolvedRoot, tracesDir: resolvedTracesDir)
        Self.pruneIfNeeded(
            fileManager: fileManager,
            root: resolvedRoot,
            tracesDir: resolvedTracesDir,
            maxDiskBytes: resolvedMaxDiskBytes,
            maxTraceAge: maxTraceAge,
            now: now()
        )

        logger.notice("Cache root initialized at \(self.root.lastPathComponent, privacy: .public)")
    }

    // MARK: - Trace (per session)

    func loadTrace(_ sessionId: String, serverId: String) -> CachedTrace? {
        guard !isRemoved(serverId) else { return nil }
        let startedAt = Date()
        var hit = false
        defer { recordLoad(startedAt: startedAt, hit: hit) }

        ensureTraceServerDir(serverId)
        let url = traceURL(sessionId, serverId: serverId)
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            let cached = try decoder.decode(CachedTrace.self, from: data)
            hit = true
            logger.debug("Cache hit: trace for \(sessionId) on \(serverId, privacy: .public) (\(cached.eventCount) events)")
            return cached
        } catch {
            decodeFailureCount += 1
            logger.warning("Cache decode failed for trace \(sessionId) on \(serverId, privacy: .public): \(error.localizedDescription)")
            try? fileManager.removeItem(at: url)
            return nil
        }
    }

    func saveTrace(_ sessionId: String, serverId: String, events: [TraceEvent], page: TracePageMetadata? = nil) {
        guard !isRemoved(serverId), deletedTraces[serverId]?.contains(sessionId) != true else { return }
        ensureTraceServerDir(serverId)
        saveTrace(
            to: traceURL(sessionId, serverId: serverId),
            sessionId: sessionId,
            scopeDescription: serverId,
            events: events,
            page: page
        )
    }

    /// What a chat's paths name (`NamedPaths`), beside its trace: it goes with it.
    func loadNamedPaths(sessionId: String, serverId: String) -> [String: NamedPaths.Answer]? {
        guard !isRemoved(serverId) else { return nil }
        return load([String: NamedPaths.Answer].self, from: namedPathsPath(sessionId, serverId: serverId))
    }

    func saveNamedPaths(_ answers: [String: NamedPaths.Answer], sessionId: String, serverId: String) {
        guard !isRemoved(serverId), deletedTraces[serverId]?.contains(sessionId) != true else { return }
        ensureTraceServerDir(serverId)
        save(answers, to: namedPathsPath(sessionId, serverId: serverId))
    }

    private func namedPathsPath(_ sessionId: String, serverId: String) -> String {
        "traces/\(serverId)/\(sessionId).paths.json"
    }

    // periphery:ignore - used by chat tests via @testable import
    func removeTrace(_ sessionId: String, serverId: String) {
        try? fileManager.removeItem(at: traceURL(sessionId, serverId: serverId))
    }

    /// Takes sessions the server no longer lists off the disk: their rows in the stored list, with every
    /// row of `workspaceId` but those of `moved` sessions, and unless they may come back (`keepsTraces`, an archive), their traces. A
    /// save already on its way brings neither back.
    func dropSessions(
        _ sessionIds: Set<String>,
        inWorkspace workspaceId: String? = nil,
        except moved: Set<String> = [],
        serverId: String,
        keepsTraces: Bool = false,
        at droppedAt: Date = Date()
    ) {
        var dropped = sessionIds
        if let stored = loadSessionList(serverId: serverId) {
            for session in stored
                where workspaceId != nil && session.workspaceId == workspaceId && !moved.contains(session.id) {
                dropped.insert(session.id)
            }
            let kept = stored.filter { !dropped.contains($0.id) }
            if kept.count != stored.count { save(kept, to: serverPath(serverId, "session-list.json")) }
        }
        for sessionId in dropped {
            droppedSessions[serverId, default: [:]][sessionId] = droppedAt
            guard !keepsTraces else { continue }
            deletedTraces[serverId, default: []].insert(sessionId)
            try? fileManager.removeItem(at: traceURL(sessionId, serverId: serverId))
            try? fileManager.removeItem(at: root.appending(path: namedPathsPath(sessionId, serverId: serverId)))
        }
    }

    // MARK: - Session List

    /// Load the recent session projection for a specific server.
    func loadSessionList(serverId: String) -> [Session]? {
        guard !isRemoved(serverId) else { return nil }
        ensureServerDir(serverId)
        return load([Session].self, from: serverPath(serverId, "session-list.json"))
    }

    /// Save the recent session projection for a specific server, as it was at `asOf`: a session dropped
    /// since stays out.
    func saveSessionList(_ sessions: [Session], serverId: String, asOf: Date = Date()) {
        guard !isRemoved(serverId) else { return }
        ensureServerDir(serverId)
        let dropped = droppedSessions[serverId] ?? [:]
        let kept = dropped.isEmpty ? sessions : sessions.filter { session in dropped[session.id].map { $0 < asOf } ?? true }
        save(kept, to: serverPath(serverId, "session-list.json"))
    }

    // MARK: - Workspaces

    /// Load workspaces for a specific server (multi-server).
    func loadWorkspaces(serverId: String) -> [Workspace]? {
        guard !isRemoved(serverId) else { return nil }
        ensureServerDir(serverId)
        return load([Workspace].self, from: serverPath(serverId, "workspaces.json"))
    }

    /// Save workspaces for a specific server (multi-server).
    func saveWorkspaces(_ workspaces: [Workspace], serverId: String) {
        guard !isRemoved(serverId) else { return }
        ensureServerDir(serverId)
        save(workspaces, to: serverPath(serverId, "workspaces.json"))
    }

    // MARK: - Skills

    /// Load skills for a specific server (multi-server).
    func loadSkills(serverId: String) -> [SkillInfo]? {
        guard !isRemoved(serverId) else { return nil }
        ensureServerDir(serverId)
        return load([SkillInfo].self, from: serverPath(serverId, "skills.json"))
    }

    /// Save skills for a specific server (multi-server).
    func saveSkills(_ skills: [SkillInfo], serverId: String) {
        guard !isRemoved(serverId) else { return }
        ensureServerDir(serverId)
        save(skills, to: serverPath(serverId, "skills.json"))
    }

    // MARK: - Server Resource Catalog

    /// Loads independently trustworthy server-global Skills and Extensions cache halves.
    func loadServerResourceCatalog(serverId: String) -> ServerResourceCatalogSnapshot? {
        guard !isRemoved(serverId) else { return nil }
        ensureServerDir(serverId)
        return load(ServerResourceCatalogSnapshot.self, from: serverPath(serverId, "resource-catalog.json"))
    }

    /// Saves independently trustworthy server-global Skills and Extensions cache halves.
    func saveServerResourceCatalog(_ snapshot: ServerResourceCatalogSnapshot, serverId: String) {
        guard !isRemoved(serverId) else { return }
        ensureServerDir(serverId)
        save(snapshot, to: serverPath(serverId, "resource-catalog.json"))
    }

    // MARK: - Skill Detail

    func loadSkillDetail(_ name: String, serverId: String) -> SkillDetail? {
        guard !isRemoved(serverId) else { return nil }
        ensureSkillDetailServerDir(serverId)
        return load(SkillDetail.self, from: skillDetailPath(serverId: serverId, name: name))
    }

    func saveSkillDetail(_ name: String, detail: SkillDetail, serverId: String) {
        guard !isRemoved(serverId) else { return }
        ensureSkillDetailServerDir(serverId)
        save(detail, to: skillDetailPath(serverId: serverId, name: name))
    }

    // MARK: - Telemetry

    func metrics() -> TimelineCacheMetrics {
        let avgLoadMs = loadSamples > 0 ? (totalLoadMs / loadSamples) : 0
        return TimelineCacheMetrics(
            rootPath: root.path,
            hits: hitCount,
            misses: missCount,
            decodeFailures: decodeFailureCount,
            writes: writeCount,
            averageLoadMs: avgLoadMs
        )
    }

    // MARK: - Disk Size

    /// Total bytes consumed by all cached files under the cache root.
    func diskSize() -> Int64 {
        Self.diskSize(fileManager: fileManager, root: root)
    }

    // MARK: - Cleanup

    /// Refuse writes and loads for a server until `resumeServer(_:)`. The caller
    /// marks synchronously when it decides to remove the server, before awaiting
    /// `removeServer(_:)`, so a resume that happens during the delete is never
    /// undone by a later mark.
    nonisolated func markRemoved(_ serverId: String) {
        removedServerIds.withLock { _ = $0.insert(serverId) }
    }

    /// Delete one server's traces, session list, workspaces, skills, skill
    /// details, and resource catalog. Other servers stay. Call `markRemoved(_:)`
    /// first so a save already in flight cannot recreate what this deletes.
    func removeServer(_ serverId: String) {
        droppedSessions[serverId] = nil
        deletedTraces[serverId] = nil
        try? fileManager.removeItem(at: traceServerDir(serverId))
        try? fileManager.removeItem(at: root.appending(path: "servers/\(serverId)", directoryHint: .isDirectory))
        logger.info("Cache removed for server \(serverId, privacy: .public)")
    }

    /// Allow writes for a server again once a later pairing of the same id commits.
    nonisolated func resumeServer(_ serverId: String) {
        removedServerIds.withLock { _ = $0.remove(serverId) }
    }

    private func isRemoved(_ serverId: String) -> Bool {
        removedServerIds.withLock { $0.contains(serverId) }
    }

    /// Clear all cached data.
    func clear() {
        try? fileManager.removeItem(at: root)
        prepareStorageDirectories()
        writeSchemaMarker()

        hitCount = 0
        missCount = 0
        decodeFailureCount = 0
        writeCount = 0
        totalLoadMs = 0
        loadSamples = 0

        logger.info("Cache cleared")
    }

    // MARK: - Private

    private static var currentSchemaMarker: CacheSchemaMarker {
        CacheSchemaMarker(generation: currentSchemaGeneration)
    }

    private static func defaultRootURL(fileManager: FileManager) -> URL {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let appRoot = caches.appending(path: AppIdentifiers.subsystem, directoryHint: .isDirectory)
        return appRoot.appending(path: "timeline-cache", directoryHint: .isDirectory)
    }

    private static func applicationSupportCacheRootURL(fileManager: FileManager) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let appRoot = appSupport.appending(path: AppIdentifiers.subsystem, directoryHint: .isDirectory)
        return appRoot.appending(path: "cache", directoryHint: .isDirectory)
    }

    /// Server-less files an earlier build wrote straight under the cache root.
    /// No server directory holds them, so Remove Server could never delete them.
    /// Runs on every launch: it names exactly these files, lists only the
    /// top level of `traces/`, and does nothing once they are gone.
    private static func removeUnscopedFiles(fileManager: FileManager, root: URL, tracesDir: URL) {
        var removed = 0
        for name in ["workspaces.json", "skills.json", "session-list.json", "skills"] {
            let url = root.appending(path: name)
            guard fileManager.fileExists(atPath: url.path) else { continue }
            if (try? fileManager.removeItem(at: url)) != nil { removed += 1 }
        }
        // Scoped traces live in per-server subdirectories; a regular file
        // directly in `traces/` is an unscoped trace.
        let topLevel = (try? fileManager.contentsOfDirectory(
            at: tracesDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        for url in topLevel where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            if (try? fileManager.removeItem(at: url)) != nil { removed += 1 }
        }
        if removed > 0 {
            logger.notice("Removed \(removed, privacy: .public) unscoped cache entries")
        }
    }

    private static func removeApplicationSupportCacheRoot(fileManager: FileManager) {
        let oldRoot = applicationSupportCacheRootURL(fileManager: fileManager)
        guard fileManager.fileExists(atPath: oldRoot.path) else { return }
        try? fileManager.removeItem(at: oldRoot)
        logger.notice("Removed previous Application Support timeline cache")
    }

    private func traceURL(_ sessionId: String, serverId: String) -> URL {
        traceServerDir(serverId).appending(path: "\(sessionId).json")
    }

    private func traceServerDir(_ serverId: String) -> URL {
        tracesDir.appending(path: serverId, directoryHint: .isDirectory)
    }

    /// Path for a server-namespaced file: `servers/<id>/<filename>`.
    private func serverPath(_ serverId: String, _ filename: String) -> String {
        "servers/\(serverId)/\(filename)"
    }

    private func skillDetailPath(serverId: String, name: String) -> String {
        serverPath(serverId, "skill-details/\(name).json")
    }

    /// Ensure the server subdirectory exists.
    private func ensureServerDir(_ serverId: String) {
        let dir = root.appending(path: "servers/\(serverId)", directoryHint: .isDirectory)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func ensureTraceServerDir(_ serverId: String) {
        let dir = traceServerDir(serverId)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func ensureSkillDetailServerDir(_ serverId: String) {
        let dir = root.appending(path: "servers/\(serverId)/skill-details", directoryHint: .isDirectory)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func load<T: Decodable>(_ type: T.Type, from filename: String) -> T? {
        let startedAt = Date()
        var hit = false
        defer { recordLoad(startedAt: startedAt, hit: hit) }

        let url = root.appending(path: filename)
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            let value = try decoder.decode(type, from: data)
            hit = true
            logger.debug("Cache hit: \(filename)")
            return value
        } catch {
            decodeFailureCount += 1
            logger.warning("Cache decode failed for \(filename): \(error.localizedDescription)")
            try? fileManager.removeItem(at: url)
            return nil
        }
    }

    private func save<T: Encodable>(_ value: T, to filename: String) {
        let url = root.appending(path: filename)
        do {
            let data = try encoder.encode(value)
            try data.write(to: url, options: .atomic)
            applyFileProtection(to: url)
            writeCount += 1
            pruneIfNeeded()
            logger.debug("Cache saved: \(filename) (\(data.count) bytes)")
        } catch {
            logger.warning("Cache write failed for \(filename): \(error.localizedDescription)")
        }
    }

    private func saveTrace(
        to url: URL,
        sessionId: String,
        scopeDescription: String,
        events: [TraceEvent],
        page: TracePageMetadata?
    ) {
        do {
            if let existingData = try? Data(contentsOf: url),
               let existing = try? decoder.decode(CachedTrace.self, from: existingData),
               existing.events == events,
               existing.page == page {
                logger.debug("Cache unchanged: trace for \(sessionId) [\(scopeDescription, privacy: .public)] (\(events.count) events, \(existingData.count) bytes)")
                return
            }

            let cached = CachedTrace(
                sessionId: sessionId,
                eventCount: events.count,
                lastEventId: events.last?.id,
                savedAt: Date(),
                events: events,
                page: page
            )
            let data = try encoder.encode(cached)

            try data.write(to: url, options: .atomic)
            applyFileProtection(to: url)
            writeCount += 1
            pruneIfNeeded()
            logger.debug("Cache saved: trace for \(sessionId) [\(scopeDescription, privacy: .public)] (\(events.count) events, \(data.count) bytes)")
        } catch {
            logger.warning("Cache write failed for trace \(sessionId) [\(scopeDescription, privacy: .public)]: \(error.localizedDescription)")
        }
    }

    private struct CacheFileEntry {
        let url: URL
        let size: Int64
        let modifiedAt: Date
    }

    private func prepareStorageDirectories() {
        Self.prepareStorageDirectories(fileManager: fileManager, root: root, tracesDir: tracesDir)
    }

    private static func prepareStorageDirectories(fileManager: FileManager, root: URL, tracesDir: URL) {
        try? fileManager.createDirectory(at: tracesDir, withIntermediateDirectories: true)
        excludeFromBackup(root)
        applyFileProtection(fileManager: fileManager, to: root)
        applyFileProtection(fileManager: fileManager, to: tracesDir)
    }

    private func writeSchemaMarker() {
        Self.writeSchemaMarker(
            fileManager: fileManager,
            schemaMarkerURL: schemaMarkerURL,
            schemaMarker: Self.currentSchemaMarker
        )
    }

    private static func prepareRootForCurrentSchema(
        fileManager: FileManager,
        root: URL,
        tracesDir: URL,
        schemaMarkerURL: URL,
        schemaMarker: CacheSchemaMarker
    ) {
        switch schemaCheck(
            fileManager: fileManager,
            root: root,
            schemaMarkerURL: schemaMarkerURL,
            schemaMarker: schemaMarker
        ) {
        case .current:
            break
        case .invalidate:
            invalidateRoot(fileManager: fileManager, root: root)
        case .unreadable:
            // Data protection: the device is locked. Deleting is never right
            // here, and a fresh marker would bless whatever is left.
            return
        }

        prepareStorageDirectories(fileManager: fileManager, root: root, tracesDir: tracesDir)
        writeSchemaMarker(fileManager: fileManager, schemaMarkerURL: schemaMarkerURL, schemaMarker: schemaMarker)
    }

    private enum SchemaCheck {
        case current
        case invalidate
        /// The marker exists but cannot be read.
        case unreadable
    }

    private static func schemaCheck(
        fileManager: FileManager,
        root: URL,
        schemaMarkerURL: URL,
        schemaMarker: CacheSchemaMarker
    ) -> SchemaCheck {
        guard fileManager.fileExists(atPath: root.path) else { return .current }
        guard fileManager.fileExists(atPath: schemaMarkerURL.path) else {
            logger.notice("Invalidating timeline cache: missing schema marker")
            return .invalidate
        }
        let data: Data
        do {
            data = try Data(contentsOf: schemaMarkerURL)
        } catch {
            logger.notice("Keeping timeline cache: schema marker unreadable: \(error.localizedDescription, privacy: .public)")
            return .unreadable
        }
        guard let stored = try? JSONDecoder().decode(CacheSchemaMarker.self, from: data),
              stored == schemaMarker else {
            logger.notice("Invalidating timeline cache: schema marker is not generation \(schemaMarker.generation, privacy: .public)")
            return .invalidate
        }
        return .current
    }

    private static func invalidateRoot(fileManager: FileManager, root: URL) {
        guard fileManager.fileExists(atPath: root.path) else { return }

        let parent = root.deletingLastPathComponent()
        let invalidatedRoot = parent.appending(
            path: "\(root.lastPathComponent)-invalidated-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )

        do {
            try fileManager.moveItem(at: root, to: invalidatedRoot)
            try? fileManager.removeItem(at: invalidatedRoot)
        } catch {
            try? fileManager.removeItem(at: root)
            logger.warning("Timeline cache root move failed during invalidation: \(error.localizedDescription)")
        }
    }

    private static func writeSchemaMarker(
        fileManager: FileManager,
        schemaMarkerURL: URL,
        schemaMarker: CacheSchemaMarker
    ) {
        do {
            let data = try JSONEncoder().encode(schemaMarker)
            try data.write(to: schemaMarkerURL, options: .atomic)
            applyFileProtection(fileManager: fileManager, to: schemaMarkerURL)
        } catch {
            logger.warning("Failed to write timeline cache schema marker: \(error.localizedDescription)")
        }
    }

    private func pruneIfNeeded() {
        Self.pruneIfNeeded(
            fileManager: fileManager,
            root: root,
            tracesDir: tracesDir,
            maxDiskBytes: maxDiskBytes,
            maxTraceAge: maxTraceAge,
            now: now()
        )
    }

    private static func pruneIfNeeded(
        fileManager: FileManager,
        root: URL,
        tracesDir: URL,
        maxDiskBytes: Int64,
        maxTraceAge: TimeInterval?,
        now: Date
    ) {
        removeExpiredTraceFiles(
            fileManager: fileManager,
            tracesDir: tracesDir,
            maxTraceAge: maxTraceAge,
            now: now
        )
        enforceDiskBudget(
            fileManager: fileManager,
            root: root,
            tracesDir: tracesDir,
            maxDiskBytes: maxDiskBytes
        )
    }

    private static func removeExpiredTraceFiles(
        fileManager: FileManager,
        tracesDir: URL,
        maxTraceAge: TimeInterval?,
        now: Date
    ) {
        guard let maxTraceAge else { return }
        let cutoff = now.addingTimeInterval(-maxTraceAge)
        var removedCount = 0
        var removedBytes: Int64 = 0

        for entry in traceFileEntries(fileManager: fileManager, tracesDir: tracesDir) where entry.modifiedAt < cutoff {
            if removeTraceFile(fileManager: fileManager, entry: entry) {
                removedCount += 1
                removedBytes += entry.size
            }
        }

        if removedCount > 0 {
            logger.info("Cache pruned expired traces count=\(removedCount, privacy: .public) bytes=\(removedBytes, privacy: .public)")
        }
    }

    private static func enforceDiskBudget(
        fileManager: FileManager,
        root: URL,
        tracesDir: URL,
        maxDiskBytes: Int64
    ) {
        var total = diskSize(fileManager: fileManager, root: root)
        guard total > maxDiskBytes else { return }

        let entries = traceFileEntries(fileManager: fileManager, tracesDir: tracesDir).sorted { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
            return lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }

        var removedCount = 0
        var removedBytes: Int64 = 0
        for entry in entries {
            guard total > maxDiskBytes else { break }
            if removeTraceFile(fileManager: fileManager, entry: entry) {
                total = max(0, total - entry.size)
                removedCount += 1
                removedBytes += entry.size
            }
        }

        if removedCount > 0 {
            logger.info("Cache pruned traces for budget count=\(removedCount, privacy: .public) bytes=\(removedBytes, privacy: .public) budget=\(maxDiskBytes, privacy: .public)")
        }
    }

    private static func diskSize(fileManager: FileManager, root: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else { continue }
            total += Int64(size)
        }
        return total
    }

    private static func traceFileEntries(fileManager: FileManager, tracesDir: URL) -> [CacheFileEntry] {
        guard let enumerator = fileManager.enumerator(
            at: tracesDir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var entries: [CacheFileEntry] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else { continue }
            entries.append(CacheFileEntry(
                url: url,
                size: Int64(size),
                modifiedAt: values.contentModificationDate ?? .distantPast
            ))
        }
        return entries
    }

    private static func removeTraceFile(fileManager: FileManager, entry: CacheFileEntry) -> Bool {
        do {
            try fileManager.removeItem(at: entry.url)
            return true
        } catch {
            logger.warning("Cache prune failed for \(entry.url.lastPathComponent, privacy: .public): \(error.localizedDescription)")
            return false
        }
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    private func applyFileProtection(to url: URL) {
        Self.applyFileProtection(fileManager: fileManager, to: url)
    }

    /// Class B, like the app-wide default: session content is unreadable while
    /// the device is locked, but live events received in the background after
    /// lock can still be written as new files.
    private static func applyFileProtection(fileManager: FileManager, to url: URL) {
        #if os(iOS)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUnlessOpen],
            ofItemAtPath: url.path
        )
        #endif
    }

    private func recordLoad(startedAt: Date, hit: Bool) {
        let elapsedMs = max(0, Int((Date().timeIntervalSince(startedAt) * 1_000.0).rounded()))
        if hit {
            hitCount += 1
        } else {
            missCount += 1
        }
        totalLoadMs += elapsedMs
        loadSamples += 1
    }
}
