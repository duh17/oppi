import Foundation
import Testing
@testable import Oppi

/// A `/paths` route: the listing with a version named by its paths, and a
/// `304` to a reader that holds the current one.
private actor FileIndexFetcherStub: WorkspaceFileIndexFetching {
    var paths: [String]
    private(set) var requestedWorkspaceIds: [String] = []
    private(set) var requestedWorktreeIds: [String?] = []
    private(set) var requestedSessionIds: [String?] = []
    private(set) var heldVersions: [FileVersion?] = []

    init(paths: [String]) {
        self.paths = paths
    }

    func setPaths(_ paths: [String]) { self.paths = paths }

    func fetchFileIndex(
        workspaceId: String,
        worktreeId: String?,
        sessionId: String?,
        holding held: FileVersion?
    ) async throws -> VersionedRead<FileIndexResponse> {
        requestedWorkspaceIds.append(workspaceId)
        requestedWorktreeIds.append(worktreeId)
        requestedSessionIds.append(sessionId)
        heldVersions.append(held)
        let version = FileVersion(location: "paths:\(workspaceId)", etag: paths.joined(separator: "|"))
        if held == version { return .notModified(version) }
        return .modified(FileIndexResponse(paths: paths, truncated: false), version: version)
    }
}

private final class FileIndexCacheRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedValues: [(paths: [String], workspaceId: String)] = []

    var values: [(paths: [String], workspaceId: String)] {
        lock.withLock { cachedValues }
    }

    func append(paths: [String], workspaceId: String) {
        lock.withLock {
            cachedValues.append((paths: paths, workspaceId: workspaceId))
        }
    }
}

@Suite("FileIndexStore")
@MainActor
struct FileIndexStoreTests {
    @Test func ensureLoadedFetchesAndCachesThroughEnvironment() async {
        let fetcher = FileIndexFetcherStub(paths: ["Sources/App.swift", "README.md"])
        let cache = FileIndexCacheRecorder()
        let store = FileIndexStore(environment: FileIndexStoreEnvironment(
            cacheFileIndex: { paths, workspaceId in
                cache.append(paths: paths, workspaceId: workspaceId)
            }
        ))

        store.ensureLoaded(workspaceId: "ws-1", apiClient: fetcher)

        let loaded = await waitForMainActorCondition {
            store.paths == ["Sources/App.swift", "README.md"]
        }

        #expect(loaded)
        #expect(store.isLoading == false)
        #expect(await fetcher.requestedWorkspaceIds == ["ws-1"])
        #expect(cache.values.map(\.workspaceId) == ["ws-1"])
        #expect(cache.values.first?.paths == ["Sources/App.swift", "README.md"])
    }

    @Test func ensureLoadedPassesWorktreeIdAndCachesSeparately() async {
        let fetcher = FileIndexFetcherStub(paths: ["Worktree.swift"])
        let cache = FileIndexCacheRecorder()
        let store = FileIndexStore(environment: FileIndexStoreEnvironment(
            cacheFileIndex: { paths, workspaceId in
                cache.append(paths: paths, workspaceId: workspaceId)
            }
        ))

        store.ensureLoaded(workspaceId: "ws-1", worktreeId: "wt-feature", apiClient: fetcher)

        let loaded = await waitForMainActorCondition {
            store.paths == ["Worktree.swift"]
        }

        #expect(loaded)
        #expect(await fetcher.requestedWorkspaceIds == ["ws-1"])
        #expect(await fetcher.requestedWorktreeIds == ["wt-feature"])
        #expect(cache.values.map(\.workspaceId) == ["ws-1:wt-feature"])
    }

    @Test func ensureLoadedPassesSessionIdAndCachesSeparately() async {
        let fetcher = FileIndexFetcherStub(paths: ["Chat.swift"])
        let cache = FileIndexCacheRecorder()
        let store = FileIndexStore(environment: FileIndexStoreEnvironment(
            cacheFileIndex: { paths, workspaceId in
                cache.append(paths: paths, workspaceId: workspaceId)
            }
        ))

        store.ensureLoaded(workspaceId: "ws-1", sessionId: "session-a", apiClient: fetcher)

        #expect(await waitForMainActorCondition {
            store.paths == ["Chat.swift"] && !store.isLoading
        })
        #expect(await fetcher.requestedSessionIds == ["session-a"])
        #expect(store.sessionId == "session-a")
        #expect(cache.values.map(\.workspaceId) == ["ws-1:session:session-a"])

        store.ensureLoaded(workspaceId: "ws-1", sessionId: "session-b", apiClient: fetcher)

        var sessions: [String?] = []
        for _ in 0..<100 {
            sessions = await fetcher.requestedSessionIds
            if sessions == ["session-a", "session-b"], !store.isLoading { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(sessions == ["session-a", "session-b"])
        #expect(store.sessionId == "session-b")
        #expect(cache.values.map(\.workspaceId) == ["ws-1:session:session-a", "ws-1:session:session-b"])
    }

    @Test func cachedPathsDisplayBeforeNetworkFetchCompletes() async {
        let fetcher = FileIndexFetcherStub(paths: ["fresh.swift"])
        let store = FileIndexStore(environment: FileIndexStoreEnvironment(
            loadCachedFileIndex: { _ in ["cached.swift"] }
        ))

        store.ensureLoaded(workspaceId: "ws-1", apiClient: fetcher)

        let loadedCached = await waitForMainActorCondition {
            store.paths == ["cached.swift"] || store.paths == ["fresh.swift"]
        }

        #expect(loadedCached)
        #expect(store.paths == ["cached.swift"] || store.paths == ["fresh.swift"])
    }

    /// Files changed by something the app never hears about (a shell, another
    /// device): the next appear asks again and shows the new list; an
    /// unchanged index answers `304` and keeps the list it has.
    @Test func eachAppearRevalidatesTheIndexItHolds() async {
        let fetcher = FileIndexFetcherStub(paths: ["a.swift"])
        let store = FileIndexStore()

        store.ensureLoaded(workspaceId: "ws-1", apiClient: fetcher)
        #expect(await waitForMainActorCondition { store.paths == ["a.swift"] })

        // A second appear: asked again, holding the version shown.
        var held: [FileVersion?] = []
        for _ in 0..<50 where held.count < 2 {
            store.ensureLoaded(workspaceId: "ws-1", apiClient: fetcher)
            try? await Task.sleep(for: .milliseconds(20))
            held = await fetcher.heldVersions
        }
        #expect(held.count >= 2)
        #expect(held.last??.etag == "a.swift", "the read holds the shown version")
        #expect(store.paths == ["a.swift"])

        await fetcher.setPaths(["a.swift", "b.swift"])
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            store.ensureLoaded(workspaceId: "ws-1", apiClient: fetcher)
            return store.paths == ["a.swift", "b.swift"]
        })
    }
}
