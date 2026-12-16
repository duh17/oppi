import Foundation
import Testing
@testable import Oppi

/// URLProtocol that answers every request with a cacheable 200.
private final class CacheableResponseProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "cache-at-rest.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let response = (try #require(HTTPURLResponse(
                url: (testUnwrap(request.url)),
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Cache-Control": "max-age=3600", "Content-Type": "application/json"]
            )))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
            client?.urlProtocol(self, didLoad: Data(#"{"secret":"session-list"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Local cache at rest", .serialized)
@MainActor
struct LocalCacheAtRestTests {
    private let fileManager = FileManager.default

    // MARK: - Transport

    @Test func serverTransportDoesNotStoreResponsesInTheSharedURLCache() async throws {
        let configuration = TunnelRoute.defaultSessionConfiguration(route: .forHost("cache-at-rest.test"))
        configuration.protocolClasses = [CacheableResponseProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: (testUnwrap(URL(string: "https://cache-at-rest.test/\(UUID().uuidString)"))))
        request.setValue("Bearer at_secret", forHTTPHeaderField: "Authorization")
        _ = try await session.data(for: request)

        #expect(URLCache.shared.cachedResponse(for: request) == nil)

        // Control: the stock default configuration does store this exchange.
        let stock = URLSessionConfiguration.default
        stock.protocolClasses = [CacheableResponseProtocol.self]
        let stockSession = URLSession(configuration: stock)
        defer { stockSession.invalidateAndCancel() }
        _ = try await stockSession.data(for: request)
        #expect(URLCache.shared.cachedResponse(for: request) != nil)
        URLCache.shared.removeCachedResponse(for: request)
    }

    // MARK: - Leftover disk cache

    @Test func purgeRemovesCFNetworkCacheFilesAndNothingElse() throws {
        let dir = try makeTempDirectory()
        defer { try? fileManager.removeItem(at: dir) }
        for name in ["Cache.db", "Cache.db-wal", "Cache.db-shm"] {
            try Data("rows".utf8).write(to: dir.appending(path: name))
        }
        let fsCachedData = dir.appending(path: "fsCachedData", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: fsCachedData, withIntermediateDirectories: true)
        try Data("body".utf8).write(to: fsCachedData.appending(path: "ABC"))
        let unrelated = dir.appending(path: "timeline-cache", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: unrelated, withIntermediateDirectories: true)

        LocalHTTPCache.purgeLeftovers(in: dir)

        let remaining = try fileManager.contentsOfDirectory(atPath: dir.path)
        #expect(remaining == ["timeline-cache"])
        LocalHTTPCache.purgeLeftovers(in: dir) // second pass with nothing to delete
        LocalHTTPCache.purgeLeftovers(in: dir.appending(path: "missing"))
    }

    // MARK: - Clear Local Cache

    @Test func clearLocalCacheWipesEveryCacheAndTheHTTPLeftovers() async throws {
        let base = try makeTempDirectory()
        defer { try? fileManager.removeItem(at: base) }
        let timeline = TimelineCache(rootURL: base.appending(path: "timeline"))
        let files = FileBrowserCache(root: base.appending(path: "files"))
        let http = base.appending(path: "http", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: http, withIntermediateDirectories: true)
        try Data("rows".utf8).write(to: http.appending(path: "Cache.db"))
        await timeline.saveWorkspaces([makeTestWorkspace(id: "w1", name: "One")], serverId: "sha256:a")
        await files.cacheFileIndex(["a.txt"], workspaceId: "w1", serverId: "sha256:a")

        await LocalCache.clear(
            timelineCache: timeline,
            fileBrowserCache: files,
            httpCacheDirectory: http
        )

        #expect(await timeline.loadWorkspaces(serverId: "sha256:a") == nil)
        #expect(await files.fileIndex(workspaceId: "w1", serverId: "sha256:a") == nil)
        #expect(!fileManager.fileExists(atPath: http.appending(path: "Cache.db").path))
        #expect(await files.diskSize() == 0)
    }

    /// The icon artwork Clear keeps on the device is part of the size Storage &
    /// About reports, and Clear takes every server's copy with the other caches.
    @Test func clearLocalCacheDeletesTheStoredIconsAndTheSizeCountsThem() async throws {
        let base = try makeTempDirectory()
        defer { try? fileManager.removeItem(at: base) }
        let timeline = TimelineCache(rootURL: base.appending(path: "timeline"))
        let files = FileBrowserCache(root: base.appending(path: "files"))
        let caches = base.appending(path: "caches", directoryHint: .isDirectory)
        let http = base.appending(path: "http", directoryHint: .isDirectory)
        let assetId = "ia_" + String(repeating: "A", count: 43)
        // Two servers, so the clear is the whole device's copy and not one folder.
        IconAssetCache.DiskStore(serverId: "sha256:a", caches: caches)
            .write(assetId: assetId, data: Data(repeating: 7, count: 4_096))
        IconAssetCache.DiskStore(serverId: "sha256:b", caches: caches)
            .write(assetId: assetId, data: Data(repeating: 7, count: 2_048))

        let before = await LocalCache.byteCount(
            timelineCache: timeline, fileBrowserCache: files, iconCaches: caches
        )
        #expect(IconAssetCache.DiskStore.storedBytes(caches: caches) == 6_144)
        #expect(before >= 6_144, "the reported size includes the stored icons")

        await LocalCache.clear(
            timelineCache: timeline,
            fileBrowserCache: files,
            httpCacheDirectory: http,
            iconCaches: caches
        )

        #expect(IconAssetCache.DiskStore.storedBytes(caches: caches) == 0)
        #expect(!fileManager.fileExists(atPath: caches.appending(path: "IconAssets").path))
        let after = await LocalCache.byteCount(
            timelineCache: timeline, fileBrowserCache: files, iconCaches: caches
        )
        #expect(after <= before - 6_144, "the cleared icons left the reported size")
    }

    /// Clear Local Cache deletes cache bytes and nothing else. App Lock lives in
    /// the App Group suite; every other setting lives in the app's own domain. Both
    /// are `Library/Preferences` plists (the group's in its own container), so the
    /// cache roots and the two marker files below prove where Clear stops: a root
    /// that widened to `Library` or to the bare Caches directory would take a
    /// marker with it.
    @Test func clearingTheCacheOnDiskKeepsSettingsAndAppLock() async throws {
        let settings = UserDefaults.standard
        let shared = SharedConstants.sharedDefaults
        let marker = UUID().uuidString
        let settingsKey = "oppi.test.clearCache.standard.\(marker)"
        let sharedKey = "oppi.test.clearCache.shared.\(marker)"
        let previousTimeout = shared.string(forKey: AppLockSettings.timeoutKey)
        defer {
            settings.removeObject(forKey: settingsKey)
            shared.removeObject(forKey: sharedKey)
            if let previousTimeout {
                shared.set(previousTimeout, forKey: AppLockSettings.timeoutKey)
            } else {
                shared.removeObject(forKey: AppLockSettings.timeoutKey)
            }
        }

        AppLockSettings.setTimeout(.immediately, in: shared)
        settings.set(marker, forKey: settingsKey)
        shared.set(marker, forKey: sharedKey)

        // Markers where preferences live: the app's Library/Preferences and the
        // App Group container the Share extension and widget read App Lock from.
        let library = try #require(fileManager.urls(for: .libraryDirectory, in: .userDomainMask).first)
        let preferences = library.appending(path: "Preferences", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: preferences, withIntermediateDirectories: true)
        let preferencesMarker = preferences.appending(path: "oppi-clear-cache-\(marker).marker")
        try Data("keep".utf8).write(to: preferencesMarker)
        let groupContainer = try #require(fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: SharedConstants.appGroupIdentifier
        ))
        let groupMarker = groupContainer.appending(path: "oppi-clear-cache-\(marker).marker")
        try Data("keep".utf8).write(to: groupMarker)

        // Cache bytes the real Clear must delete, through the real default roots.
        let caches = try #require(fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let cachesNeighbour = caches.appending(path: "oppi-clear-cache-\(marker).marker")
        try Data("keep".utf8).write(to: cachesNeighbour)
        let timeline = TimelineCache()
        let files = FileBrowserCache()
        await timeline.saveWorkspaces([makeTestWorkspace(id: "w1", name: "One")], serverId: "sha256:a")
        await files.cacheFileIndex(["a.txt"], workspaceId: "w1", serverId: "sha256:a")
        #expect(await timeline.diskSize() > 0)

        defer {
            try? fileManager.removeItem(at: preferencesMarker)
            try? fileManager.removeItem(at: groupMarker)
            try? fileManager.removeItem(at: cachesNeighbour)
        }

        await LocalCache.clear()

        // Caches gone.
        #expect(await timeline.loadWorkspaces(serverId: "sha256:a") == nil)
        #expect(await files.fileIndex(workspaceId: "w1", serverId: "sha256:a") == nil)

        // Settings, App Lock, and their storage still there.
        #expect(AppLockSettings.timeout(in: shared) == .immediately)
        #expect(settings.string(forKey: settingsKey) == marker)
        #expect(shared.string(forKey: sharedKey) == marker)
        #expect(fileManager.fileExists(atPath: preferencesMarker.path))
        #expect(fileManager.fileExists(atPath: groupMarker.path))
        #expect(fileManager.fileExists(atPath: cachesNeighbour.path))
    }

    // MARK: - Remove Server

    @Test func removingAServerDeletesItsCachedDataAndLeavesOtherServersAlone() async throws {
        let base = try makeTempDirectory()
        defer { try? fileManager.removeItem(at: base) }
        let (coordinator, timeline, files) = makeCoordinator(base: base)
        let gone = makeServer(id: "sha256:cache-gone")
        let kept = makeServer(id: "sha256:cache-kept")
        coordinator.serverStore.addOrUpdate(gone)
        coordinator.serverStore.addOrUpdate(kept)
        // Both pairings set up through a server that answers `/server/info`.
        coordinator._serverInfoBootstrapForTesting = { _, _ in makeTestServerInfo() }
        await coordinator.switchToTestServer(gone)
        let goneConnection = coordinator.activeConnection
        await coordinator.switchToTestServer(kept)

        await timeline.saveWorkspaces([makeTestWorkspace(id: "w-disk", name: "Disk")], serverId: gone.id)
        await timeline.saveTrace("s1", serverId: gone.id, events: [makeTraceEvent()])
        // Worktree keys and indexes of workspaces no catalog lists any more belong to the server too.
        await files.cacheFileIndex(["a"], workspaceId: "w-disk", serverId: gone.id)
        await files.cacheFileIndex(["b"], workspaceId: "w-disk:worktree-1", serverId: gone.id)
        await files.cacheFileIndex(["c"], workspaceId: "w-orphan", serverId: gone.id)
        await timeline.saveWorkspaces([makeTestWorkspace(id: "w-kept", name: "Kept")], serverId: kept.id)
        await timeline.saveTrace("s1", serverId: kept.id, events: [makeTraceEvent()])
        // The same workspace id on another server is a different cache entry.
        await files.cacheFileIndex(["kept"], workspaceId: "w-disk", serverId: kept.id)
        goneConnection.workspaceStore.upsert(makeTestWorkspace(id: "w-memory", name: "Memory"), serverId: gone.id)
        _ = goneConnection.sessionStore.upsert(makeTestSession(id: "s1", name: "S"))
        let dictionary = DictationDictionaryCache.shared
        dictionary.store(["Gone"], serverId: gone.id, workspaceId: nil)
        dictionary.store(["Gone"], serverId: gone.id, workspaceId: "w-disk")
        dictionary.store(["Kept"], serverId: kept.id, workspaceId: nil)
        defer {
            for id in [gone.id, kept.id] {
                dictionary.forget(serverId: id)
                dictionary.resumeServer(id)
            }
        }

        await coordinator.removeServer(id: gone.id)

        #expect(dictionary.selection(serverId: gone.id, workspaceId: nil) == nil)
        #expect(dictionary.selection(serverId: gone.id, workspaceId: "w-disk") == nil)
        #expect(dictionary.selection(serverId: kept.id, workspaceId: nil) == ["Kept"])

        #expect(await timeline.loadWorkspaces(serverId: gone.id) == nil)
        #expect(await timeline.loadTrace("s1", serverId: gone.id) == nil)
        for key in ["w-disk", "w-disk:worktree-1", "w-orphan"] {
            #expect(await files.fileIndex(workspaceId: key, serverId: gone.id) == nil)
        }
        #expect(goneConnection.workspaceStore.workspacesByServer[gone.id] == nil)
        #expect(goneConnection.sessionStore.sessions(forServer: gone.id).isEmpty)
        #expect(await timeline.loadWorkspaces(serverId: kept.id) != nil)
        #expect(await timeline.loadTrace("s1", serverId: kept.id) != nil)
        #expect(await files.fileIndex(workspaceId: "w-disk", serverId: kept.id) == ["kept"])
        #expect(coordinator.activeServerId == kept.id)
    }

    @Test func savesArrivingAfterRemovalDoNotRecreateTheCacheUntilTheServerIsPairedAgain() async throws {
        let base = try makeTempDirectory()
        defer { try? fileManager.removeItem(at: base) }
        let (coordinator, timeline, files) = makeCoordinator(base: base)
        let server = makeServer(id: "sha256:cache-late")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.restoreActiveServer(server.id)
        await timeline.saveSessionList([makeTestSession(id: "s1", name: "S")], serverId: server.id)
        let dictionary = DictationDictionaryCache.shared
        dictionary.store(["Before"], serverId: server.id, workspaceId: nil)
        defer {
            dictionary.forget(serverId: server.id)
            dictionary.resumeServer(server.id)
        }

        await coordinator.removeServer(id: server.id)

        // In-flight work finishing after the wipe: list refresh, workspace load,
        // trace save, skills, file-index fetch, dictionary read.
        dictionary.store(["Late"], serverId: server.id, workspaceId: nil)
        dictionary.store(["Late"], serverId: server.id, workspaceId: "w1")
        #expect(dictionary.selection(serverId: server.id, workspaceId: nil) == nil)
        #expect(dictionary.selection(serverId: server.id, workspaceId: "w1") == nil)
        await timeline.saveSessionList([makeTestSession(id: "s1", name: "Late")], serverId: server.id)
        await timeline.saveWorkspaces([makeTestWorkspace(id: "w1", name: "Late")], serverId: server.id)
        await timeline.saveTrace("s1", serverId: server.id, events: [makeTraceEvent()])
        await files.cacheFileIndex(["late"], workspaceId: "w1", serverId: server.id)
        #expect(await timeline.loadSessionList(serverId: server.id) == nil)
        #expect(await timeline.loadWorkspaces(serverId: server.id) == nil)
        #expect(await timeline.loadTrace("s1", serverId: server.id) == nil)
        #expect(await files.fileIndex(workspaceId: "w1", serverId: server.id) == nil)
        #expect(!fileManager.fileExists(atPath: base.appending(path: "timeline/servers/\(server.id)").path))
        #expect(!fileManager.fileExists(atPath: base.appending(path: "timeline/traces/\(server.id)").path))

        // Paired again through a server that answers `/server/info`.
        coordinator._serverInfoBootstrapForTesting = { _, _ in makeTestServerInfo() }
        #expect(await coordinator.addTestServer(server, switchTo: false) == .pairedWithoutSelection)

        await timeline.saveSessionList([makeTestSession(id: "s1", name: "Again")], serverId: server.id)
        await files.cacheFileIndex(["again"], workspaceId: "w1", serverId: server.id)
        dictionary.store(["Again"], serverId: server.id, workspaceId: nil)
        #expect(dictionary.selection(serverId: server.id, workspaceId: nil) == ["Again"])
        #expect(await timeline.loadSessionList(serverId: server.id)?.map(\.name) == ["Again"])
        #expect(await files.fileIndex(workspaceId: "w1", serverId: server.id) == ["again"])
    }

    @Test func aFailedRepairAfterRemovalKeepsTheCacheClosed() async throws {
        let base = try makeTempDirectory()
        defer { try? fileManager.removeItem(at: base) }
        let (coordinator, timeline, files) = makeCoordinator(base: base)
        let server = makeServer(id: "sha256:cache-failed-repair")
        coordinator.serverStore.addOrUpdate(server)
        coordinator.restoreActiveServer(server.id)

        await coordinator.removeServer(id: server.id)
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            throw APIError.server(status: 401, message: "Unauthorized")
        }
        #expect(await coordinator.addServerReady(server, switchTo: false) == .failed)

        // A trace save still in flight from before the removal lands now.
        await timeline.saveTrace("s1", serverId: server.id, events: [makeTraceEvent()])
        await files.cacheFileIndex(["late"], workspaceId: "w1", serverId: server.id)
        #expect(await timeline.loadTrace("s1", serverId: server.id) == nil)
        #expect(await files.fileIndex(workspaceId: "w1", serverId: server.id) == nil)
        #expect(!fileManager.fileExists(atPath: base.appending(path: "timeline/traces/\(server.id)").path))
    }

    /// A removal that ran while a re-pair held the row skipped its purge; the re-pair failing
    /// then purges, and the dictionary copy goes with the other caches.
    @Test func aFailedPairingPurgesTheDictionaryCopyASkippedRemovalLeft() async throws {
        let base = try makeTempDirectory()
        defer { try? fileManager.removeItem(at: base) }
        let (coordinator, _, _) = makeCoordinator(base: base)
        let server = makeServer(id: "sha256:cache-skipped-purge")
        let dictionary = DictationDictionaryCache.shared
        dictionary.store(["Stale"], serverId: server.id, workspaceId: nil)
        defer {
            dictionary.forget(serverId: server.id)
            dictionary.resumeServer(server.id)
        }
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            throw APIError.server(status: 401, message: "Unauthorized")
        }

        #expect(await coordinator.addServerReady(server, switchTo: false) == .failed)

        #expect(dictionary.selection(serverId: server.id, workspaceId: nil) == nil)
        // A dictionary read still in flight from before lands now.
        dictionary.store(["Late"], serverId: server.id, workspaceId: nil)
        #expect(dictionary.selection(serverId: server.id, workspaceId: nil) == nil)
    }

    @Test func unscopedFileBrowserEntriesFromOlderBuildsAreDeletedOnce() async throws {
        let base = try makeTempDirectory()
        defer { try? fileManager.removeItem(at: base) }
        let legacy = base.appending(path: "0123456789abcdef", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("[\"old\"]".utf8).write(to: legacy.appending(path: "index.json"))

        let files = FileBrowserCache(root: base)
        await files.cacheFileIndex(["new"], workspaceId: "w1", serverId: "sha256:a")
        let relaunched = FileBrowserCache(root: base)

        #expect(!fileManager.fileExists(atPath: legacy.path))
        #expect(await relaunched.fileIndex(workspaceId: "w1", serverId: "sha256:a") == ["new"])
    }

    @Test func removingTheLastServerDeletesItsCacheAndEmptiesThePairing() async throws {
        let base = try makeTempDirectory()
        defer { try? fileManager.removeItem(at: base) }
        let (coordinator, timeline, _) = makeCoordinator(base: base)
        let only = makeServer(id: "sha256:cache-only")
        coordinator.serverStore.addOrUpdate(only)
        coordinator.restoreActiveServer(only.id)
        await timeline.saveSessionList([makeTestSession(id: "s1", name: "S")], serverId: only.id)

        await coordinator.removeServer(id: only.id)

        #expect(coordinator.serverStore.servers.isEmpty)
        #expect(coordinator.activeServerId == nil)
        #expect(await timeline.loadSessionList(serverId: only.id) == nil)
    }

    // MARK: - Helpers

    private func makeTempDirectory() throws -> URL {
        let url = fileManager.temporaryDirectory.appending(path: "cache-at-rest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeCoordinator(base: URL) -> (ConnectionCoordinator, TimelineCache, FileBrowserCache) {
        UserDefaults.standard.removeObject(forKey: "pairedServerIds")
        KeychainService.deleteAllServers()
        let timeline = TimelineCache(rootURL: base.appending(path: "timeline"))
        let files = FileBrowserCache(root: base.appending(path: "files"))
        let serverStore = ServerStore()
        serverStore.load()
        let coordinator = ConnectionCoordinator(
            serverStore: serverStore,
            timelineCache: timeline,
            fileBrowserCache: files
        )
        coordinator._initialLANEndpointForTesting = { _ in nil }
        coordinator._serverInfoBootstrapForTesting = { _, _ in throw URLError(.timedOut) }
        return (coordinator, timeline, files)
    }

    private func makeServer(id: String) -> PairedServer {
        let credentials = ServerCredentials(
            host: "localhost",
            port: 7749,
            token: "sk_test",
            name: id,
            scheme: .https,
            serverFingerprint: id,
            tlsCertFingerprint: nil
        )
        guard let server = PairedServer(from: credentials, sortOrder: 0) else {
            preconditionFailure("Failed to create PairedServer for test")
        }
        return server
    }

    private func makeTraceEvent() -> TraceEvent {
        TraceEvent(
            id: "evt-1",
            type: .assistant,
            timestamp: "2026-02-11T00:00:00Z",
            text: "cached",
            tool: nil,
            args: nil,
            output: nil,
            toolCallId: nil,
            toolName: nil,
            isError: nil,
            thinking: nil
        )
    }
}
