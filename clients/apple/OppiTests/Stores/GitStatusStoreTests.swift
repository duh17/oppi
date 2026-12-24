import Foundation
import Testing
@testable import Oppi

/// GitStatusStore keeps each checkout's status apart, says when one is still
/// on its way or failed, and fetches tracked checkouts again on reconnect.
@Suite("GitStatusStore")
@MainActor
struct GitStatusStoreTests {

    // MARK: - Pushes

    @Test func pushUpdatesATrackedCheckoutOnly() {
        let store = GitStatusStore()
        store.loadInitial(workspaceId: "ws-1", apiClient: nil, gitStatusEnabled: true)

        store.handleGitStatusPush(workspaceId: "ws-1", status: makeGitStatus(branch: "main", dirtyCount: 3))
        store.handleGitStatusPush(workspaceId: "ws-OTHER", status: makeGitStatus(branch: "other", dirtyCount: 5))

        #expect(store.status(workspaceId: "ws-1", worktreeId: nil)?.dirtyCount == 3)
        #expect(store.status(workspaceId: "ws-OTHER", worktreeId: nil) == nil, "No screen tracks that workspace")
        #expect(!store.tracks(workspaceId: "ws-OTHER", worktreeId: nil))
    }

    // MARK: - Checkouts side by side

    /// The owner's stuck Git pane: a chat loading its own checkout after a
    /// pinned Git pane loaded another took the store from the pane, which then
    /// read "Loading Git status…" forever. Each checkout keeps its own status.
    @Test func aLaterCheckoutDoesNotTakeAnEarlierOnesStatus() async {
        let store = GitStatusStore()
        store.loadInitial(workspaceId: "ws-1", worktreeId: nil, apiClient: StubFetcher(), gitStatusEnabled: true)
        store.loadInitial(workspaceId: "ws-1", worktreeId: "wt-feature", apiClient: StubFetcher(), gitStatusEnabled: true)
        store.loadInitial(workspaceId: "ws-2", worktreeId: nil, apiClient: StubFetcher(), gitStatusEnabled: true)
        await settle(store, [("ws-1", nil), ("ws-1", "wt-feature"), ("ws-2", nil)])

        #expect(store.status(workspaceId: "ws-1", worktreeId: nil)?.branch == "ws-1/main")
        #expect(store.status(workspaceId: "ws-1", worktreeId: WorkspaceWorktree.mainId)?.branch == "ws-1/main",
                "nil and the main worktree's id are the same checkout")
        #expect(store.status(workspaceId: "ws-1", worktreeId: "wt-feature")?.branch == "ws-1/wt-feature")
        #expect(store.status(workspaceId: "ws-2", worktreeId: nil)?.branch == "ws-2/main")
    }

    // MARK: - Awaiting, failure, retry

    @Test func awaitingUntilLoadedThenNotAwaiting() async {
        let store = GitStatusStore()
        #expect(store.isAwaitingStatus(workspaceId: "ws-1", worktreeId: nil), "Not asked for yet")
        store.loadInitial(workspaceId: "ws-1", apiClient: StubFetcher(), gitStatusEnabled: true)
        #expect(store.isAwaitingStatus(workspaceId: "ws-1", worktreeId: nil), "First fetch in flight")
        await settle(store, [("ws-1", nil)])
        #expect(!store.isAwaitingStatus(workspaceId: "ws-1", worktreeId: nil))
        #expect(store.loadError(workspaceId: "ws-1", worktreeId: nil) == nil)
    }

    /// A failed first fetch ends the wait with its reason (the panel's Retry),
    /// and the retry's success clears it.
    @Test func aFailedFetchReportsItsErrorAndARetryClearsIt() async {
        let store = GitStatusStore()
        store.loadInitial(workspaceId: "ws-1", apiClient: StubFetcher(fails: true), gitStatusEnabled: true)
        await settle(store, [("ws-1", nil)])
        #expect(store.status(workspaceId: "ws-1", worktreeId: nil) == nil)
        #expect(store.loadError(workspaceId: "ws-1", worktreeId: nil) != nil, "Failed, not loading forever")

        store.loadInitial(workspaceId: "ws-1", apiClient: StubFetcher(), gitStatusEnabled: true)
        #expect(store.loadError(workspaceId: "ws-1", worktreeId: nil) == nil, "Retrying reads as loading again")
        await settle(store, [("ws-1", nil)])
        #expect(store.status(workspaceId: "ws-1", worktreeId: nil)?.branch == "ws-1/main")
        #expect(store.loadError(workspaceId: "ws-1", worktreeId: nil) == nil)
    }

    /// A Git pane restored before the connection has a client stays on its way,
    /// and the event stream's connect fetches it.
    @Test func aCheckoutAskedForWithoutAClientLoadsOnConnect() async {
        let store = GitStatusStore()
        store.loadInitial(workspaceId: "ws-1", worktreeId: "wt-feature", apiClient: nil, gitStatusEnabled: true)
        #expect(store.isAwaitingStatus(workspaceId: "ws-1", worktreeId: "wt-feature"))
        #expect(store.loadError(workspaceId: "ws-1", worktreeId: "wt-feature") == nil)

        store.refreshTracked(apiClient: StubFetcher())
        await settle(store, [("ws-1", "wt-feature")])
        #expect(store.status(workspaceId: "ws-1", worktreeId: "wt-feature")?.branch == "ws-1/wt-feature")
    }

    /// A reconnect fetches every tracked checkout again: pushes sent while the
    /// stream was down are lost.
    @Test func refreshTrackedFetchesEveryTrackedCheckout() async {
        let store = GitStatusStore()
        store.loadInitial(workspaceId: "ws-1", apiClient: nil, gitStatusEnabled: true)
        store.loadInitial(workspaceId: "ws-2", apiClient: nil, gitStatusEnabled: true)
        store.loadInitial(workspaceId: "ws-off", apiClient: nil, gitStatusEnabled: false)
        store.handleGitStatusPush(workspaceId: "ws-1", status: makeGitStatus(branch: "stale", dirtyCount: 9))

        store.refreshTracked(apiClient: StubFetcher())
        await settle(store, [("ws-1", nil), ("ws-2", nil)])
        #expect(store.status(workspaceId: "ws-1", worktreeId: nil)?.branch == "ws-1/main")
        #expect(store.status(workspaceId: "ws-2", worktreeId: nil)?.branch == "ws-2/main")
        #expect(store.status(workspaceId: "ws-off", worktreeId: nil) == nil, "Git status off stays off")
    }

    // MARK: - Removed worktrees

    /// A worktree removed on the server answers 404 forever; every reconnect
    /// (each foreground) asked for it again. Live checkouts still refresh, the
    /// removed one keeps its error on screen, and nothing reads as loading.
    @Test func refreshTrackedSkipsACheckoutTheServerNoLongerHas() async {
        let store = GitStatusStore()
        let fetcher = CountingFetcher(missing: ["wt-gone-1", "wt-gone-2"])
        let live: [(String, String?)] = [("ws-1", nil), ("ws-1", "wt-live")]
        let gone: [(String, String?)] = [("ws-1", "wt-gone-1"), ("ws-1", "wt-gone-2")]
        for (workspaceId, worktreeId) in live + gone {
            store.loadInitial(workspaceId: workspaceId, worktreeId: worktreeId, apiClient: fetcher)
        }
        await settle(store, live + gone)
        #expect(await fetcher.total == 4)

        // Two reconnects.
        for round in 1...2 {
            store.refreshTracked(apiClient: fetcher)
            await waitForFetches(fetcher, live, count: 1 + round)
            await settle(store, gone)
        }

        // N = 4 tracked, K = 2 removed: each reconnect asks for the 2 live ones only.
        let mainAsks = await fetcher.count("ws-1", nil)
        let liveAsks = await fetcher.count("ws-1", "wt-live")
        let goneAsks = [await fetcher.count("ws-1", "wt-gone-1"), await fetcher.count("ws-1", "wt-gone-2")]
        let totalAsks = await fetcher.total
        #expect(mainAsks == 3)
        #expect(liveAsks == 3)
        #expect(goneAsks == [1, 1], "A removed worktree is not asked for again")
        #expect(totalAsks == 8)
        #expect(store.status(workspaceId: "ws-1", worktreeId: "wt-live")?.branch == "ws-1/wt-live")
        #expect(store.loadError(workspaceId: "ws-1", worktreeId: "wt-gone-1") == "Worktree not found",
                "A screen still on it keeps showing why")
        #expect(!store.isAwaitingStatus(workspaceId: "ws-1", worktreeId: "wt-gone-1"), "No spinner")
    }

    /// Opening the removed checkout again is an explicit ask: it fetches, and
    /// once the server has it again a reconnect refreshes it as before.
    @Test func openingARemovedCheckoutAsksTheServerAgain() async {
        let store = GitStatusStore()
        let fetcher = CountingFetcher(missing: ["wt-gone"])
        store.loadInitial(workspaceId: "ws-1", worktreeId: "wt-gone", apiClient: fetcher)
        await settle(store, [("ws-1", "wt-gone")])
        store.refreshTracked(apiClient: fetcher)
        await settle(store, [("ws-1", "wt-gone")])
        let asksAfterReconnect = await fetcher.count("ws-1", "wt-gone")
        #expect(asksAfterReconnect == 1)

        await fetcher.restore("wt-gone")
        store.loadInitial(workspaceId: "ws-1", worktreeId: "wt-gone", apiClient: fetcher)
        await settle(store, [("ws-1", "wt-gone")])
        let asksAfterReopen = await fetcher.count("ws-1", "wt-gone")
        #expect(asksAfterReopen == 2)
        #expect(store.status(workspaceId: "ws-1", worktreeId: "wt-gone")?.branch == "ws-1/wt-gone")

        store.refreshTracked(apiClient: fetcher)
        await waitForFetches(fetcher, [("ws-1", "wt-gone")], count: 3)
        let asksAfterSecondReconnect = await fetcher.count("ws-1", "wt-gone")
        #expect(asksAfterSecondReconnect == 3, "Tracked again on reconnect")
    }

    /// The main checkout has no "removed": a 404 there (a workspace that is
    /// gone or not yet synced) is retried on every reconnect, as before.
    @Test func refreshTrackedStillRetriesTheMainCheckoutAfterA404() async {
        let store = GitStatusStore()
        let fetcher = CountingFetcher(missing: [WorkspaceWorktree.mainId])
        store.loadInitial(workspaceId: "ws-1", apiClient: fetcher)
        await settle(store, [("ws-1", nil)])

        store.refreshTracked(apiClient: fetcher)
        await waitForFetches(fetcher, [("ws-1", nil)], count: 2)
        let mainAsks = await fetcher.count("ws-1", nil)
        #expect(mainAsks == 2)
    }

    /// Two chats of one project, each in a folder of its own: apart, and a reconnect
    /// asks only for the one still on screen.
    @Test func eachSessionsFolderIsApartAndAPausedOneIsNotRefreshed() async {
        let store = GitStatusStore()
        let fetcher = CountingFetcher(missing: [])
        for session in ["s-1", "s-2"] { store.loadInitial(workspaceId: "ws-1", sessionId: session, apiClient: fetcher) }
        await waitForFetches(fetcher, [("ws-1", "s-1"), ("ws-1", "s-2")], count: 1)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            ["s-1", "s-2"].allSatisfy { (session: String) in
                store.status(workspaceId: "ws-1", worktreeId: nil, sessionId: session)?.branch == "ws-1/\(session)"
            }
        })
        #expect(!store.tracks(workspaceId: "ws-1", worktreeId: nil), "Neither is the project's own checkout")

        store.pause(workspaceId: "ws-1", worktreeId: nil, sessionId: "s-1")
        store.refreshTracked(apiClient: fetcher)
        await waitForFetches(fetcher, [("ws-1", "s-2")], count: 2)
        let pausedAsks = await fetcher.count("ws-1", "s-1")
        #expect(pausedAsks == 1)
        #expect(store.status(workspaceId: "ws-1", worktreeId: nil, sessionId: "s-1") != nil, "Its status waits for the way back")

        store.loadInitial(workspaceId: "ws-1", sessionId: "s-1", apiClient: fetcher)
        await waitForFetches(fetcher, [("ws-1", "s-1")], count: 2)
        store.refreshTracked(apiClient: fetcher)
        await waitForFetches(fetcher, [("ws-1", "s-1")], count: 3)
    }

    // MARK: - Disabled and invalidation

    @Test func disabledGitIsTrackedWithNoStatusAndNotAwaiting() {
        let store = GitStatusStore()
        store.loadInitial(workspaceId: "ws-1", apiClient: StubFetcher(), gitStatusEnabled: false)
        #expect(store.tracks(workspaceId: "ws-1", worktreeId: nil))
        #expect(store.status(workspaceId: "ws-1", worktreeId: nil) == nil)
        #expect(!store.isAwaitingStatus(workspaceId: "ws-1", worktreeId: nil))
    }

    @Test func invalidationKeepsTheShownStatusWhenRefreshCannotStart() {
        let store = GitStatusStore()
        store.loadInitial(workspaceId: "ws-1", apiClient: nil, gitStatusEnabled: true)
        store.handleGitStatusPush(workspaceId: "ws-1", status: makeGitStatus(branch: "main", dirtyCount: 3))

        store.invalidate(workspaceId: "ws-1")

        #expect(store.status(workspaceId: "ws-1", worktreeId: nil)?.dirtyCount == 3, "Invalidation should not blank the bar")
        #expect(!store.isAwaitingStatus(workspaceId: "ws-1", worktreeId: nil))
    }

    @Test func invalidationWithDisabledGitClearsTheShownStatus() {
        let store = GitStatusStore()
        store.loadInitial(workspaceId: "ws-1", apiClient: nil, gitStatusEnabled: true)
        store.handleGitStatusPush(workspaceId: "ws-1", status: makeGitStatus(branch: "main", dirtyCount: 3))

        store.invalidate(workspaceId: "ws-1", gitStatusEnabled: false)

        #expect(store.status(workspaceId: "ws-1", worktreeId: nil) == nil)
    }

    @Test func reloadingACheckoutKeepsItsStatusWhileFetching() {
        let store = GitStatusStore()
        store.loadInitial(workspaceId: "ws-1", apiClient: nil, gitStatusEnabled: true)
        store.handleGitStatusPush(workspaceId: "ws-1", status: makeGitStatus(branch: "main", dirtyCount: 5))

        store.loadInitial(workspaceId: "ws-1", apiClient: StubFetcher(), gitStatusEnabled: true)
        #expect(store.status(workspaceId: "ws-1", worktreeId: nil)?.dirtyCount == 5, "No flash while it refetches")
        #expect(!store.isAwaitingStatus(workspaceId: "ws-1", worktreeId: nil))
    }

    // MARK: - Helpers

    /// Waits until none of `checkouts` is still fetching.
    private func settle(_ store: GitStatusStore, _ checkouts: [(String, String?)]) async {
        for _ in 0..<200 {
            let busy = checkouts.contains { workspaceId, worktreeId in
                store.status(workspaceId: workspaceId, worktreeId: worktreeId) == nil
                    && store.loadError(workspaceId: workspaceId, worktreeId: worktreeId) == nil
            }
            if !busy { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("The store's fetches did not settle")
    }

    /// Waits until the fetcher was asked for each of `checkouts` `count` times.
    private func waitForFetches(_ fetcher: CountingFetcher, _ checkouts: [(String, String?)], count: Int) async {
        let pairs = checkouts.map { [$0.0, $0.1 ?? WorkspaceWorktree.mainId] }
        let reached = await waitForTestCondition(timeout: .seconds(2)) {
            for pair in pairs where await fetcher.count(pair[0], pair[1]) < count { return false }
            return true
        }
        #expect(reached, "The store did not ask for every live checkout")
    }

    /// Counts asks per checkout; a worktree in `missing` answers the server's
    /// 404 for a removed checkout.
    private actor CountingFetcher: WorkspaceGitStatusFetching {
        private var missing: Set<String>
        private var asks: [String: Int] = [:]

        init(missing: Set<String>) { self.missing = missing }

        var total: Int { asks.values.reduce(0, +) }

        func count(_ workspaceId: String, _ worktreeId: String?) -> Int {
            asks["\(workspaceId)/\(worktreeId ?? WorkspaceWorktree.mainId)", default: 0]
        }

        func restore(_ worktreeId: String) { missing.remove(worktreeId) }

        func getGitStatus(workspaceId: String, worktreeId: String?, selectedSessionId: String?) async throws -> GitStatus {
            let worktreeId = selectedSessionId ?? worktreeId ?? WorkspaceWorktree.mainId
            asks["\(workspaceId)/\(worktreeId)", default: 0] += 1
            if missing.contains(worktreeId) { throw APIError.server(status: 404, message: "Worktree not found") }
            return GitStatus(
                isGitRepo: true, branch: "\(workspaceId)/\(worktreeId)", headSha: "abc1234",
                ahead: 0, behind: 0, dirtyCount: 0, untrackedCount: 0, stagedCount: 0, files: [], totalFiles: 0,
                addedLines: 0, removedLines: 0, stashCount: 0, lastCommitMessage: nil, lastCommitDate: nil, recentCommits: []
            )
        }
    }

    /// Answers each checkout with a branch named after it, or fails, without a URLSession.
    private struct StubFetcher: WorkspaceGitStatusFetching {
        var fails = false

        struct Failure: Error {}

        func getGitStatus(workspaceId: String, worktreeId: String?, selectedSessionId: String?) async throws -> GitStatus {
            if fails { throw Failure() }
            return GitStatus(
                isGitRepo: true, branch: "\(workspaceId)/\(worktreeId ?? "nil")", headSha: "abc1234",
                ahead: 0, behind: 0, dirtyCount: 0, untrackedCount: 0, stagedCount: 0, files: [], totalFiles: 0,
                addedLines: 0, removedLines: 0, stashCount: 0, lastCommitMessage: nil, lastCommitDate: nil, recentCommits: []
            )
        }
    }

    private func makeGitStatus(branch: String, dirtyCount: Int) -> GitStatus {
        GitStatus(
            isGitRepo: true, branch: branch, headSha: "abc1234", ahead: 0, behind: 0, dirtyCount: dirtyCount,
            untrackedCount: 0, stagedCount: 0, files: [], totalFiles: dirtyCount, addedLines: 0, removedLines: 0,
            stashCount: 0, lastCommitMessage: "test commit", lastCommitDate: nil, recentCommits: []
        )
    }
}
