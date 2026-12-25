import Testing
import Foundation
@testable import Oppi

private func decodeSessionSummaryJSON(_ json: String) throws -> SessionSummary {
    let data = Data(json.utf8)
    return try JSONDecoder().decode(SessionSummary.self, from: data)
}

@Suite("SessionStore Partitioning")
@MainActor
struct SessionStorePartitioningTests {

    // MARK: - Server partitioning

    @Test func sessionsPartitionedByServer() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "s1"))

        store.switchServer(to: "srv2")
        store.upsert(makeTestSession(id: "s2"))

        #expect(store.sessions.count == 1)
        #expect(store.sessions[0].id == "s2")

        store.switchServer(to: "srv1")
        #expect(store.sessions.count == 1)
        #expect(store.sessions[0].id == "s1")
    }

    @Test func sparseSessionUpdateKeepsLaunchParent() throws {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        var child = makeTestSession(id: "child")
        child.parentSessionId = "root"
        store.upsert(child)

        // A full `state` record decoded without the parent must not detach the child.
        var update = makeTestSession(id: "child")
        update.status = .busy
        store.upsert(update)

        #expect(store.session(id: "child")?.parentSessionId == "root")
        #expect(store.session(id: "child")?.status == .busy)
    }

    /// A subagent the server shows inside its session: opening its chat gives the app its record and then
    /// its summaries. The chat has them, and the list gets no row.
    @Test func anUnlistedSessionIsFollowedWithoutARow() throws {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsertManySummaries([SessionSummary(from: makeTestSession(id: "lead", workspaceId: "w1", status: .busy))])
        let json = Data(#"{"id":"lead.2","workspaceId":"w1","parentSessionId":"lead","unlisted":true,"status":"busy","createdAt":0,"lastActivity":1000,"messageCount":1,"tokens":{"input":0,"output":0},"cost":0}"#.utf8)
        let worker = try JSONDecoder().decode(Session.self, from: json)
        let summary = try JSONDecoder().decode(SessionSummary.self, from: JSONEncoder().encode(SessionSummary(from: worker)))

        store.upsert(worker)
        store.applySummary(summary)
        #expect(store.session(id: "lead.2")?.status == .busy)

        // A sparse update must not make a row of it.
        store.upsert(makeTestSession(id: "lead.2", workspaceId: "w1", status: .ready))
        #expect(store.session(id: "lead.2")?.status == .ready)
        #expect(store.listProjectionSessions.map(\.id) == ["lead"])

        // Nor a whole new set of sessions, as a cached list gives.
        store.sessions = store.sessions
        #expect(store.session(id: "lead.2") != nil)
        #expect(store.listProjectionSessions.map(\.id) == ["lead"])
    }

    /// A row from before the server said so goes as soon as it does, whichever way the record comes.
    @Test func aRowLeavesOnceItsSessionIsUnlisted() {
        for caches in [true, false] {
            let store = SessionStore()
            store.switchServer(to: "srv1")
            var worker = makeTestSession(id: "lead.2", workspaceId: "w1", status: .busy)
            store.upsert(worker)
            #expect(store.listProjectionSessions.count == 1)
            worker.isUnlisted = true
            _ = caches ? store.cacheSessionForNavigation(worker) : store.upsert(worker)
            #expect(store.session(id: "lead.2")?.isUnlisted == true)
            #expect(store.listProjectionSessions.isEmpty)
        }
    }

    @Test func sessionsForSpecificServer() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "s1"))
        store.switchServer(to: "srv2")
        store.upsert(makeTestSession(id: "s2"))

        #expect(store.sessions(forServer: "srv1").count == 1)
        #expect(store.sessions(forServer: "srv1")[0].id == "s1")
        #expect(store.sessions(forServer: "nonexistent").isEmpty)
    }

    @Test func listProjectionPartitionedByServerAndWorkspace() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "s1", workspaceId: "w1"))
        store.upsert(makeTestSession(id: "s2", workspaceId: "w2"))

        store.switchServer(to: "srv2")
        store.upsert(makeTestSession(id: "s3", workspaceId: "w1"))

        #expect(store.listProjectionSessions.map(\.id) == ["s3"])
        #expect(store.listProjectionSessions(workspaceId: "w1").map(\.id) == ["s3"])

        store.switchServer(to: "srv1")
        #expect(Set(store.listProjectionSessions.map(\.id)) == Set(["s1", "s2"]))
        #expect(store.listProjectionSessions(workspaceId: "w1").map(\.id) == ["s1"])
    }

    @Test func listProjectionMirrorsSnapshotAndRemove() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "local", workspaceId: "w1", status: .busy))

        store.applyServerSnapshot([
            makeTestSession(id: "remote", workspaceId: "w1", status: .ready)
        ])

        #expect(Set(store.listProjectionSessions.map(\.id)) == Set(["local", "remote"]))

        store.remove(id: "local")
        #expect(store.listProjectionSessions.map(\.id) == ["remote"])
    }

    @Test func upsertManyAppliesOneMergedBatch() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "existing", workspaceId: "w1", status: .ready))

        let didMutate = store.upsertMany([
            makeTestSession(id: "new-a", workspaceId: "w1", status: .busy),
            makeTestSession(id: "existing", workspaceId: "w1", status: .stopped),
            makeTestSession(id: "new-b", workspaceId: "w2", status: .ready)
        ])

        #expect(didMutate)
        #expect(store.session(id: "existing")?.status == .stopped)
        #expect(Set(store.listProjectionSessions.map(\.id)) == Set(["existing", "new-a", "new-b"]))
        #expect(Set(store.listProjectionSessions(workspaceId: "w1").map(\.id)) == Set(["existing", "new-a"]))
    }

    @Test func upsertManyReturnsFalseForUnchangedBatch() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let session = makeTestSession(id: "s1", workspaceId: "w1", status: .ready)
        store.upsert(session)

        #expect(!store.upsertMany([session]))
    }

    @Test func upsertManySummariesStoresAttentionCountsByServer() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        var summary = SessionSummary(from: makeTestSession(id: "s1", workspaceId: "w1", status: .ready))
        summary.pendingAskCount = 1

        #expect(store.upsertManySummaries([summary]))
        #expect(store.listPendingAskCount(for: "s1") == 1)

        store.switchServer(to: "srv2")
        #expect(store.listPendingAskCount(for: "s1") == 0)

        store.switchServer(to: "srv1")
        summary.pendingAskCount = 0
        #expect(store.upsertManySummaries([summary]))
        #expect(store.listPendingAskCount(for: "s1") == 0)
    }

    @Test func summaryMissingPendingAskCountPreservesExistingAttention() throws {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        var initial = SessionSummary(from: makeTestSession(id: "s1", workspaceId: "w1", status: .busy))
        initial.pendingAskCount = 2
        store.upsertManySummaries([initial])

        let missingCountSummary = try decodeSessionSummaryJSON(
            #"""
            {
              "id": "s1",
              "workspaceId": "w1",
              "status": "busy",
              "createdAt": 1700000000000,
              "lastActivity": 1700000001000,
              "messageCount": 1,
              "tokens": { "input": 0, "output": 0 },
              "cost": 0
            }
            """#
        )
        #expect(!missingCountSummary.hasPendingAskCount)

        store.applySummary(missingCountSummary)

        #expect(store.listPendingAskCount(for: "s1") == 2)
    }

    @Test func summaryPendingAskCountZeroAuthoritativelyClearsAttention() throws {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        var initial = SessionSummary(from: makeTestSession(id: "s1", workspaceId: "w1", status: .busy))
        initial.pendingAskCount = 2
        store.upsertManySummaries([initial])

        let clearingSummary = try decodeSessionSummaryJSON(
            #"""
            {
              "id": "s1",
              "workspaceId": "w1",
              "status": "busy",
              "createdAt": 1700000000000,
              "lastActivity": 1700000001000,
              "messageCount": 1,
              "tokens": { "input": 0, "output": 0 },
              "cost": 0,
              "pendingAskCount": 0
            }
            """#
        )
        #expect(clearingSummary.hasPendingAskCount)

        store.applySummary(clearingSummary)

        #expect(store.listPendingAskCount(for: "s1") == 0)
    }

    @Test func allSessionsSpansServers() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "s1", lastActivity: Date(timeIntervalSince1970: 100)))
        store.switchServer(to: "srv2")
        store.upsert(makeTestSession(id: "s2", lastActivity: Date(timeIntervalSince1970: 200)))

        let all = store.allSessions
        #expect(all.count == 2)
        #expect(all[0].id == "s2")
    }

    @Test func findSessionAcrossServers() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "s1"))
        store.switchServer(to: "srv2")
        store.upsert(makeTestSession(id: "s2"))

        let found = store.findSession(id: "s1")
        #expect(found?.session.id == "s1")
        #expect(found?.serverId == "srv1")
        #expect(store.findSession(id: "missing") == nil)
    }

    // MARK: - Upsert

    @Test func upsertReturnsFalseWhenUnchanged() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let s = makeTestSession(id: "s1")
        store.upsert(s)
        #expect(store.upsert(s) == false)
    }

    @Test func upsertPreservesContextUsageWhenIncomingUpdateOmitsIt() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        var initial = makeTestSession(id: "s1", status: .busy, model: "anthropic/claude-sonnet-4-0")
        initial.contextTokens = 123_000
        initial.contextWindow = 200_000
        store.upsert(initial)

        let stopped = makeTestSession(id: "s1", status: .stopped, model: "anthropic/claude-sonnet-4-0")
        store.upsert(stopped)

        #expect(store.session(id: "s1")?.status == .stopped)
        #expect(store.session(id: "s1")?.contextTokens == 123_000)
        #expect(store.session(id: "s1")?.contextWindow == 200_000)
    }

    @Test func upsertPreservesLastNonZeroContextUsageWhenIncomingUpdateReportsZero() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        var initial = makeTestSession(id: "s1", status: .busy, model: "openai-codex/gpt-5.4")
        initial.contextTokens = 142_198
        initial.contextWindow = 272_000
        store.upsert(initial)

        var stopped = makeTestSession(id: "s1", status: .stopped, model: "openai-codex/gpt-5.4")
        stopped.contextTokens = 0
        stopped.contextWindow = 272_000
        store.upsert(stopped)

        #expect(store.session(id: "s1")?.status == .stopped)
        #expect(store.session(id: "s1")?.contextTokens == 142_198)
    }

    @Test func upsertPreservesWorkingTurnStartWhenIncomingBusyUpdateOmitsIt() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        let turnStart = Date(timeIntervalSince1970: 1_700_000_123)
        let initial = makeTestSession(id: "s1", status: .busy, currentTurnStartedAt: turnStart)
        store.upsert(initial)

        let incoming = makeTestSession(id: "s1", status: .busy, currentTurnStartedAt: nil)
        store.upsert(incoming)

        #expect(store.session(id: "s1")?.currentTurnStartedAt == turnStart)
    }

    @Test func upsertPreservesWorkspaceContextAndModelWhenIncomingUpdateOmitsThem() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        let initial = makeTestSession(
            id: "s1",
            workspaceId: "w1",
            workspaceName: "Oppi",
            status: .stopped,
            model: "openai-codex/gpt-5.4"
        )
        store.upsert(initial)

        let incoming = makeTestSession(id: "s1", workspaceId: nil, workspaceName: nil, status: .stopped, model: nil)
        store.upsert(incoming)

        #expect(store.session(id: "s1")?.workspaceId == "w1")
        #expect(store.session(id: "s1")?.workspaceName == "Oppi")
        #expect(store.session(id: "s1")?.model == "openai-codex/gpt-5.4")
    }

    @Test func summaryAndFullStateMergesPreserveAgentPresentationSnapshot() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        var launched = makeTestSession(id: "s1", workspaceId: "w1", status: .busy)
        launched.launch = SessionLaunchMetadata(
            agentId: "agent-reviewer",
            agentIcon: .symbol("checkmark.shield")
        )
        store.upsert(launched)

        let partial = makeTestSession(id: "s1", workspaceId: "w1", status: .ready)
        store.upsert(partial)

        #expect(store.session(id: "s1")?.launch?.agentId == "agent-reviewer")
        #expect(store.session(id: "s1")?.launch?.agentIcon == .symbol("checkmark.shield"))
        #expect(store.listProjectionSessions.first?.launch?.agentIcon == .symbol("checkmark.shield"))
    }

    @Test func partialLaunchMetadataMergesAgentIdentityFieldsIndividually() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        var launched = makeTestSession(id: "s1", workspaceId: "w1", status: .busy)
        launched.launch = SessionLaunchMetadata(
            agentId: "agent-reviewer",
            agentIcon: .symbol("checkmark.shield")
        )
        store.upsert(launched)

        var sparse = makeTestSession(id: "s1", workspaceId: "w1", status: .ready)
        sparse.launch = SessionLaunchMetadata(agentId: "agent-reviewer", agentIcon: nil)
        store.upsert(sparse)

        #expect(store.session(id: "s1")?.launch?.agentId == "agent-reviewer")
        #expect(store.session(id: "s1")?.launch?.agentIcon == .symbol("checkmark.shield"))
        #expect(store.listProjectionSessions.first?.launch?.agentIcon == .symbol("checkmark.shield"))
    }

    @Test func applyServerSnapshotPreservesWorkspaceContextAndModelWhenSnapshotOmitsThem() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        let local = makeTestSession(
            id: "s1",
            workspaceId: "w1",
            workspaceName: "Oppi",
            status: .stopped,
            model: "openai-codex/gpt-5.4"
        )
        store.upsert(local)

        let remote = makeTestSession(id: "s1", workspaceId: nil, workspaceName: nil, status: .stopped, model: nil)
        store.applyServerSnapshot([remote])

        #expect(store.session(id: "s1")?.workspaceId == "w1")
        #expect(store.session(id: "s1")?.workspaceName == "Oppi")
        #expect(store.session(id: "s1")?.model == "openai-codex/gpt-5.4")
    }

    @Test func applyWorkspaceRecentSnapshotNormalizesMissingWorkspaceContext() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        let incoming = makeTestSession(id: "s1", workspaceId: nil, status: .stopped)
        store.applyWorkspaceRecentSnapshot(workspaceId: "w1", worktreeId: "main", summaries: [SessionSummary(from: incoming)])

        #expect(store.session(id: "s1")?.workspaceId == "w1")
    }

    @Test func cacheSessionForNavigationDoesNotAddArchiveRowToListProjection() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        let hot = makeTestSession(id: "hot", workspaceId: "w1", status: .stopped)
        store.applyWorkspaceRecentSnapshot(workspaceId: "w1", worktreeId: "main", summaries: [SessionSummary(from: hot)])

        let archived = makeTestSession(
            id: "archived",
            workspaceId: "w1",
            status: .stopped,
            createdAt: Date(timeIntervalSince1970: 1_600_000_000),
            lastActivity: Date(timeIntervalSince1970: 1_600_000_000)
        )
        store.cacheSessionForNavigation(archived)

        #expect(store.session(id: "archived")?.workspaceId == "w1")
        #expect(store.listProjectionSessions(workspaceId: "w1").map(\.id) == ["hot"])
    }

    @Test func applySummaryUsesUpsertMergeSemantics() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        var initial = makeTestSession(id: "s1", status: .busy, model: "openai-codex/gpt-5.4")
        initial.contextTokens = 99
        store.upsert(initial)

        var projected = makeTestSession(id: "s1", status: .ready, model: "openai-codex/gpt-5.4")
        projected.contextTokens = nil
        let changed = store.applySummary(SessionSummary(from: projected))

        #expect(changed)
        #expect(store.session(id: "s1")?.status == .ready)
        #expect(store.session(id: "s1")?.contextTokens == 99)
    }

    @Test func applySummaryPreservesExistingSessionWarnings() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        var initial = makeTestSession(id: "s1", status: .ready)
        initial.warnings = ["Configured Agent tool is unavailable and was dropped from this session: foo."]
        store.upsert(initial)

        var projected = makeTestSession(id: "s1", status: .busy)
        projected.warnings = nil
        #expect(store.applySummary(SessionSummary(from: projected)))
        #expect(store.session(id: "s1")?.status == .busy)
        #expect(store.session(id: "s1")?.warnings == [
            "Configured Agent tool is unavailable and was dropped from this session: foo."
        ])
    }

    @Test func lossyLifecycleSummariesPreserveFocusedChangedFilesAndContextScope() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let workspaceRoot = "/Users/test/workspace/oppi"
        let absoluteSourcePath = "\(workspaceRoot)/server/src/session-events.ts"
        let absoluteReadmePath = "\(workspaceRoot)/README.md"

        var fullState = makeTestSession(
            id: "s1",
            workspaceId: "w1",
            status: .busy,
            lastActivity: Date(timeIntervalSince1970: 100)
        )
        fullState.changeStats = SessionChangeStats(
            mutatingToolCalls: 1,
            filesChanged: 1,
            changedFiles: [absoluteSourcePath],
            changedFilesOverflow: nil
        )
        store.upsert(fullState)

        var filteredSummary = SessionSummary(from: makeTestSession(
            id: "s1",
            workspaceId: "w1",
            status: .ready,
            lastActivity: Date(timeIntervalSince1970: 200)
        ))
        filteredSummary.changeStats = SessionChangeStats(
            mutatingToolCalls: 1,
            filesChanged: 1,
            changedFiles: [],
            changedFilesOverflow: 1
        )

        #expect(store.applySummary(filteredSummary))
        #expect(store.session(id: "s1")?.changeStats?.changedFiles == [absoluteSourcePath])
        #expect(store.session(id: "s1")?.changeStats?.filesChanged == 1)
        #expect(store.session(id: "s1")?.changeStats?.changedFilesOverflow == nil)

        var usefulSummary = filteredSummary
        usefulSummary.status = .busy
        usefulSummary.lastActivity = Date(timeIntervalSince1970: 300)
        usefulSummary.changeStats = SessionChangeStats(
            mutatingToolCalls: 2,
            filesChanged: 2,
            changedFiles: ["server/src/session-events.ts", "README.md"],
            changedFilesOverflow: nil
        )
        #expect(store.applySummary(usefulSummary))
        #expect(store.session(id: "s1")?.changeStats?.changedFiles == ["server/src/session-events.ts", "README.md"])
        #expect(store.session(id: "s1")?.changeStats?.filesChanged == 2)
        #expect(store.session(id: "s1")?.changeStats?.changedFilesOverflow == nil)

        var repeatedLifecycleSummary = filteredSummary
        repeatedLifecycleSummary.status = .ready
        repeatedLifecycleSummary.lastActivity = Date(timeIntervalSince1970: 400)
        #expect(store.applySummary(repeatedLifecycleSummary))
        #expect(store.session(id: "s1")?.changeStats?.changedFiles == ["server/src/session-events.ts", "README.md"])
        #expect(store.session(id: "s1")?.changeStats?.filesChanged == 2)

        var fullStateUpdate = makeTestSession(
            id: "s1",
            workspaceId: "w1",
            status: .busy,
            lastActivity: Date(timeIntervalSince1970: 500)
        )
        fullStateUpdate.changeStats = SessionChangeStats(
            mutatingToolCalls: 3,
            filesChanged: 2,
            changedFiles: [absoluteSourcePath, absoluteReadmePath],
            changedFilesOverflow: nil
        )
        #expect(store.upsert(fullStateUpdate))

        let gitStatus = GitStatus(
            isGitRepo: true,
            branch: "main",
            headSha: "abc1234",
            ahead: 0,
            behind: 0,
            dirtyCount: 2,
            untrackedCount: 0,
            stagedCount: 0,
            files: [
                GitFileStatus(status: " M", path: "server/src/session-events.ts", addedLines: 10, removedLines: 4),
                GitFileStatus(status: " M", path: "README.md", addedLines: 4, removedLines: 0),
            ],
            totalFiles: 2,
            addedLines: 14,
            removedLines: 4,
            stashCount: 0,
            lastCommitMessage: "test",
            lastCommitDate: nil,
            recentCommits: []
        )
        let changedFiles = store.session(id: "s1")?.changeStats?.changedFiles ?? []
        let scope = SessionScopedGitStatus.filter(
            gitStatus: gitStatus,
            sessionChangedFiles: changedFiles
        )

        #expect(scope.touchedFiles.compactMap(\.gitFile).map(\.path) == ["server/src/session-events.ts", "README.md"])
    }

    @Test func staleSummaryPreservesExistingChangeStats() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        var fullState = makeTestSession(
            id: "s1",
            workspaceId: "w1",
            status: .busy,
            lastActivity: Date(timeIntervalSince1970: 100)
        )
        fullState.changeStats = SessionChangeStats(
            mutatingToolCalls: 3,
            filesChanged: 2,
            changedFiles: ["src/App.swift", "README.md"],
            changedFilesOverflow: nil
        )
        store.upsert(fullState)

        var staleSummary = SessionSummary(from: makeTestSession(
            id: "s1",
            workspaceId: "w1",
            status: .ready,
            lastActivity: Date(timeIntervalSince1970: 200)
        ))
        staleSummary.changeStats = SessionChangeStats(
            mutatingToolCalls: 2,
            filesChanged: 1,
            changedFiles: ["src/App.swift"],
            changedFilesOverflow: nil
        )

        #expect(store.applySummary(staleSummary))
        #expect(store.session(id: "s1")?.changeStats?.mutatingToolCalls == 3)
        #expect(store.session(id: "s1")?.changeStats?.changedFiles == ["src/App.swift", "README.md"])
        #expect(store.session(id: "s1")?.changeStats?.filesChanged == 2)
    }

    @Test func lossySummaryPreservesDistinctFullStatePaths() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let distinctPaths = ["/outside/src/App.swift", "src/App.swift"]

        var fullState = makeTestSession(
            id: "s1",
            workspaceId: "w1",
            status: .busy,
            lastActivity: Date(timeIntervalSince1970: 100)
        )
        fullState.changeStats = SessionChangeStats(
            mutatingToolCalls: 2,
            filesChanged: distinctPaths.count,
            changedFiles: distinctPaths,
            changedFilesOverflow: nil
        )
        store.upsert(fullState)

        var lossySummary = SessionSummary(from: makeTestSession(
            id: "s1",
            workspaceId: "w1",
            status: .ready,
            lastActivity: Date(timeIntervalSince1970: 200)
        ))
        lossySummary.changeStats = SessionChangeStats(
            mutatingToolCalls: 2,
            filesChanged: distinctPaths.count,
            changedFiles: [],
            changedFilesOverflow: distinctPaths.count
        )

        #expect(store.applySummary(lossySummary))
        #expect(store.session(id: "s1")?.changeStats?.changedFiles == distinctPaths)
        #expect(store.session(id: "s1")?.changeStats?.filesChanged == distinctPaths.count)
        #expect(store.session(id: "s1")?.changeStats?.changedFilesOverflow == nil)
    }

    @Test func completeSummaryUsesItsNewerPathProjection() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        var fullState = makeTestSession(
            id: "s1",
            workspaceId: "w1",
            status: .busy,
            lastActivity: Date(timeIntervalSince1970: 100)
        )
        fullState.changeStats = SessionChangeStats(
            mutatingToolCalls: 1,
            filesChanged: 1,
            changedFiles: ["/outside/src/App.swift"],
            changedFilesOverflow: nil
        )
        store.upsert(fullState)

        var completeSummary = SessionSummary(from: makeTestSession(
            id: "s1",
            workspaceId: "w1",
            status: .busy,
            lastActivity: Date(timeIntervalSince1970: 200)
        ))
        completeSummary.changeStats = SessionChangeStats(
            mutatingToolCalls: 2,
            filesChanged: 2,
            changedFiles: ["src/App.swift", "README.md"],
            changedFilesOverflow: nil
        )

        #expect(store.applySummary(completeSummary))
        #expect(store.session(id: "s1")?.changeStats?.changedFiles == ["src/App.swift", "README.md"])
        #expect(store.session(id: "s1")?.changeStats?.filesChanged == 2)
        #expect(store.session(id: "s1")?.changeStats?.changedFilesOverflow == nil)
    }

    @Test func summaryIngestionLanesShareLossyChangeStatsMerge() {
        let lanes = [
            "applySummary",
            "upsertManySummaries",
            "applyWorkspaceRecentSnapshot",
            "applyRecentWorkspaceSummaries",
            "applyRecentWorkspaceSummaryProjection",
        ]

        for lane in lanes {
            let store = SessionStore()
            store.switchServer(to: "srv1")
            var fullState = makeTestSession(
                id: "s1",
                workspaceId: "w1",
                status: .busy,
                lastActivity: Date(timeIntervalSince1970: 100)
            )
            fullState.changeStats = SessionChangeStats(
                mutatingToolCalls: 2,
                filesChanged: 2,
                changedFiles: ["/outside/src/App.swift", "src/App.swift"],
                changedFilesOverflow: nil
            )
            store.upsert(fullState)

            var lossySummary = SessionSummary(from: makeTestSession(
                id: "s1",
                workspaceId: "w1",
                status: .ready,
                lastActivity: Date(timeIntervalSince1970: 200)
            ))
            lossySummary.changeStats = SessionChangeStats(
                mutatingToolCalls: 2,
                filesChanged: 2,
                changedFiles: [],
                changedFilesOverflow: 2
            )

            switch lane {
            case "applySummary":
                _ = store.applySummary(lossySummary)
            case "upsertManySummaries":
                _ = store.upsertManySummaries([lossySummary])
            case "applyWorkspaceRecentSnapshot":
                _ = store.applyWorkspaceRecentSnapshot(workspaceId: "w1", worktreeId: "main", summaries: [lossySummary])
            case "applyRecentWorkspaceSummaries":
                _ = store.applyRecentWorkspaceSummaries(workspaceIds: Set(["w1"]), summaries: [lossySummary])
            case "applyRecentWorkspaceSummaryProjection":
                _ = store.applyRecentWorkspaceSummaryProjection(workspaceIds: Set(["w1"]), summaries: [lossySummary])
            default:
                Issue.record("Unhandled summary lane: \(lane)")
            }

            let stats = store.session(id: "s1")?.changeStats
            #expect(stats?.changedFiles == ["/outside/src/App.swift", "src/App.swift"], "lane: \(lane)")
            #expect(stats?.changedFilesOverflow == nil, "lane: \(lane)")
        }
    }

    @Test func staleSummaryDoesNotRegressReadySessionToBusy() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let completedAt = Date(timeIntervalSince1970: 200)
        let turnStartedAt = Date(timeIntervalSince1970: 100)

        store.upsert(makeTestSession(
            id: "s1",
            status: .ready,
            lastActivity: completedAt,
            currentTurnStartedAt: nil
        ))

        let staleBusy = makeTestSession(
            id: "s1",
            status: .busy,
            lastActivity: turnStartedAt,
            currentTurnStartedAt: turnStartedAt
        )
        let changed = store.applySummary(SessionSummary(from: staleBusy))

        #expect(!changed)
        #expect(store.session(id: "s1")?.status == .ready)
        #expect(store.session(id: "s1")?.currentTurnStartedAt == nil)
        #expect(store.session(id: "s1")?.lastActivity == completedAt)
    }

    @Test func staleSummaryDoesNotRegressBusySessionToReady() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let turnStartedAt = Date(timeIntervalSince1970: 200)
        let staleAt = Date(timeIntervalSince1970: 100)

        store.upsert(makeTestSession(
            id: "s1",
            status: .busy,
            lastActivity: turnStartedAt,
            currentTurnStartedAt: turnStartedAt
        ))

        let staleReady = makeTestSession(
            id: "s1",
            status: .ready,
            lastActivity: staleAt,
            currentTurnStartedAt: nil
        )
        let changed = store.applySummary(SessionSummary(from: staleReady))

        #expect(!changed)
        #expect(store.session(id: "s1")?.status == .busy)
        #expect(store.session(id: "s1")?.currentTurnStartedAt == turnStartedAt)
        #expect(store.session(id: "s1")?.lastActivity == turnStartedAt)
    }

    // MARK: - Remove

    @Test func removeClearsActiveSessionId() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "s1"))
        store.activeSessionId = "s1"

        store.remove(id: "s1")
        #expect(store.activeSessionId == nil)
        #expect(store.sessions.isEmpty)
    }

    // MARK: - Server removal

    @Test func removeServerClearsPartition() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "s1"))
        store.switchServer(to: "srv2")

        store.removeServer("srv1")
        #expect(store.sessions(forServer: "srv1").isEmpty)
    }

    @Test func removeActiveServerClearsId() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.removeServer("srv1")
        #expect(store.activeServerId == nil)
    }

    // MARK: - Snapshot merge

    @Test func snapshotReplacesData() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        // "old" is stopped and old enough to be dropped by the merge window
        store.upsert(makeTestSession(
            id: "old",
            status: .stopped,
            createdAt: Date(timeIntervalSinceNow: -600)
        ))

        let snapshot = [
            makeTestSession(id: "new1", lastActivity: Date(timeIntervalSince1970: 200)),
            makeTestSession(id: "new2", lastActivity: Date(timeIntervalSince1970: 100)),
        ]
        store.applyServerSnapshot(snapshot)

        #expect(store.sessions.count == 2)
        #expect(store.sessions[0].id == "new1")
    }

    @Test func snapshotPreservesActiveSessions() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "local-active", status: .busy))

        store.applyServerSnapshot([makeTestSession(id: "server-only")])

        let ids = Set(store.sessions.map(\.id))
        #expect(ids.contains("server-only"))
        #expect(ids.contains("local-active"))
    }

    @Test func snapshotPreservesRecentStopped() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "recent", status: .stopped, createdAt: Date()))

        store.applyServerSnapshot([makeTestSession(id: "server-only")])

        let ids = Set(store.sessions.map(\.id))
        #expect(ids.contains("recent"))
    }

    @Test func snapshotPreservesLastNonZeroContextUsageWhenServerSnapshotReportsZero() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        var local = makeTestSession(id: "s1", status: .stopped, model: "openai-codex/gpt-5.4")
        local.contextTokens = 142_198
        local.contextWindow = 272_000
        store.upsert(local)

        var remote = makeTestSession(id: "s1", status: .stopped, model: "openai-codex/gpt-5.4")
        remote.contextTokens = 0
        remote.contextWindow = 272_000
        store.applyServerSnapshot([remote])

        #expect(store.session(id: "s1")?.contextTokens == 142_198)
    }

    @Test func snapshotDropsOldStopped() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(
            id: "old",
            status: .stopped,
            createdAt: Date(timeIntervalSinceNow: -600)
        ))

        store.applyServerSnapshot([makeTestSession(id: "server-only")])

        let ids = Set(store.sessions.map(\.id))
        #expect(!ids.contains("old"))
    }

    // MARK: - Workspace recent snapshots

    @Test func workspaceRecentSnapshotPrunesMissingWorkspaceRows() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        store.upsert(makeTestSession(id: "active-old", workspaceId: "w1", status: .busy, lastActivity: now))
        store.upsert(makeTestSession(
            id: "old-stopped",
            workspaceId: "w1",
            status: .stopped,
            lastActivity: now.addingTimeInterval(-10 * 86_400)
        ))
        store.upsert(makeTestSession(id: "other-workspace", workspaceId: "w2", status: .busy, lastActivity: now))

        store.applyWorkspaceRecentSnapshot(
            workspaceId: "w1",
            worktreeId: "main",
            summaries: [
                SessionSummary(from: makeTestSession(id: "incoming", workspaceId: "w1", status: .ready, lastActivity: now)),
                SessionSummary(from: makeTestSession(id: "recent-stopped", workspaceId: "w1", status: .stopped, lastActivity: now.addingTimeInterval(-60)))
            ],
            requestStartedAt: now
        )

        let ids = Set(store.sessions.map(\.id))
        #expect(ids.contains("incoming"))
        #expect(ids.contains("recent-stopped"))
        #expect(ids.contains("other-workspace"))
        #expect(!ids.contains("active-old"))
        #expect(!ids.contains("old-stopped"))
    }

    /// The workspace screen's poll lists one worktree; a thread's children run in theirs. They must stay
    /// listed (and keep their pending asks) instead of dropping out until their next summary.
    @Test func worktreeSnapshotKeepsOtherWorktreesRows() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        let lead = makeTestSession(id: "lead", workspaceId: "w1", status: .busy, lastActivity: now)
        var child = makeTestSession(id: "child", workspaceId: "w1", status: .busy, lastActivity: now)
        child.worktreeId = "wt_child"
        child.parentSessionId = "lead"
        var gone = makeTestSession(id: "gone", workspaceId: "w1", status: .busy, lastActivity: now)
        gone.worktreeId = WorkspaceWorktree.mainId
        var asking = SessionSummary(from: child)
        asking.pendingAskCount = 1
        store.upsertManySummaries([SessionSummary(from: lead), asking, SessionSummary(from: gone)])

        store.applyWorkspaceRecentSnapshot(
            workspaceId: "w1",
            worktreeId: WorkspaceWorktree.mainId,
            summaries: [SessionSummary(from: lead)],
            requestStartedAt: now
        )

        let listed = store.listProjectionSessions(workspaceId: "w1")
        #expect(Set(listed.map(\.id)) == ["lead", "child"])
        #expect(listed.first { $0.id == "child" }?.status == .busy)
        #expect(store.listPendingAskCount(for: "child") == 1)
    }

    @Test func recentWorkspaceSummariesPruneMissingRowsForKnownWorkspaces() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        store.upsert(makeTestSession(id: "stale-working", workspaceId: "w1", status: .busy, lastActivity: now.addingTimeInterval(-7_200)))
        store.upsert(makeTestSession(id: "fresh-server", workspaceId: "w1", status: .stopped, lastActivity: now))
        store.upsert(makeTestSession(id: "unloaded-workspace", workspaceId: "w3", status: .busy, lastActivity: now))

        store.applyRecentWorkspaceSummaries(
            workspaceIds: Set(["w1", "w2"]),
            summaries: [
                SessionSummary(from: makeTestSession(id: "fresh-server", workspaceId: "w1", status: .stopped, lastActivity: now)),
                SessionSummary(from: makeTestSession(id: "other-known", workspaceId: "w2", status: .ready, lastActivity: now.addingTimeInterval(-60)))
            ],
            requestStartedAt: now
        )

        let ids = Set(store.listProjectionSessions.map(\.id))
        #expect(ids.contains("fresh-server"))
        #expect(ids.contains("other-known"))
        #expect(ids.contains("unloaded-workspace"))
        #expect(!ids.contains("stale-working"))
    }

    @Test func recentWorkspaceSummaryProjectionPrunesListButKeepsCachedSession() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        store.upsert(makeTestSession(id: "open-archive", workspaceId: "w1", status: .stopped, lastActivity: now.addingTimeInterval(-86_400)))
        store.upsert(makeTestSession(id: "fresh-server", workspaceId: "w1", status: .ready, lastActivity: now))
        store.activeSessionId = "open-archive"

        store.applyRecentWorkspaceSummaryProjection(
            workspaceIds: Set(["w1"]),
            summaries: [
                SessionSummary(from: makeTestSession(id: "fresh-server", workspaceId: "w1", status: .ready, lastActivity: now))
            ],
            requestStartedAt: now
        )

        let backingIds = Set(store.sessions.map(\.id))
        let projectionIds = Set(store.listProjectionSessions.map(\.id))
        #expect(backingIds.contains("open-archive"))
        #expect(projectionIds.contains("fresh-server"))
        #expect(!projectionIds.contains("open-archive"))
        #expect(store.activeSessionId == "open-archive")
    }

    @Test func deletedWorkingSessionDoesNotResurrectAfterProjectionRefreshAndUnrelatedSummary() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)

        let deletedWorking = makeTestSession(
            id: "mcp-proof",
            workspaceId: "w1",
            status: .busy,
            createdAt: now.addingTimeInterval(-600),
            lastActivity: now.addingTimeInterval(-300)
        )
        let other = makeTestSession(
            id: "other",
            workspaceId: "w1",
            status: .ready,
            createdAt: now.addingTimeInterval(-500),
            lastActivity: now.addingTimeInterval(-100)
        )
        store.upsert(deletedWorking)
        store.upsert(other)

        // Authoritative /sessions/recent omits the deleted working session.
        store.applyRecentWorkspaceSummaryProjection(
            workspaceIds: Set(["w1"]),
            summaries: [SessionSummary(from: other)],
            requestStartedAt: now
        )

        #expect(!store.listProjectionSessions.contains(where: { $0.id == "mcp-proof" }))
        #expect(store.session(id: "mcp-proof") == nil)

        // An unrelated summary event must never resurrect the pruned row.
        let otherBusy = makeTestSession(
            id: "other",
            workspaceId: "w1",
            status: .busy,
            createdAt: now.addingTimeInterval(-500),
            lastActivity: now.addingTimeInterval(10)
        )
        _ = store.applySummary(SessionSummary(from: otherBusy))

        #expect(store.listProjectionSessions.map(\.id) == ["other"])
        #expect(store.session(id: "mcp-proof") == nil)
    }

    @Test func recentWorkspaceSummaryProjectionKeepsWorkingRowsTheSnapshotCannotList() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        // Started after the refresh began, and in a workspace the catalog does not hold yet.
        store.upsert(makeTestSession(
            id: "just-started",
            workspaceId: "w1",
            status: .starting,
            createdAt: now.addingTimeInterval(5),
            lastActivity: now.addingTimeInterval(5)
        ))
        store.upsert(makeTestSession(id: "new-workspace", workspaceId: "w2", status: .busy, lastActivity: now))

        store.applyRecentWorkspaceSummaryProjection(
            workspaceIds: Set(["w1"]),
            summaries: [],
            requestStartedAt: now
        )

        #expect(store.session(id: "just-started")?.status == .starting)
        #expect(store.session(id: "new-workspace")?.status == .busy)
    }

    @Test func unrelatedUpdatesDoNotResurrectPrunedArchiveSessionIntoListProjection() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)

        // Opened from the archive, in a worktree the workspace poll below does not list.
        var archive = makeTestSession(
            id: "open-archive",
            workspaceId: "w1",
            status: .stopped,
            createdAt: now.addingTimeInterval(-86_400),
            lastActivity: now.addingTimeInterval(-86_400)
        )
        archive.worktreeId = "wt-archive"
        let activeA = makeTestSession(
            id: "active-a",
            workspaceId: "w1",
            status: .ready,
            createdAt: now.addingTimeInterval(-300),
            lastActivity: now
        )
        let activeB = makeTestSession(
            id: "active-b",
            workspaceId: "w1",
            status: .ready,
            createdAt: now.addingTimeInterval(-200),
            lastActivity: now
        )
        store.upsertMany([archive, activeA, activeB])

        store.applyRecentWorkspaceSummaryProjection(
            workspaceIds: Set(["w1"]),
            summaries: [SessionSummary(from: activeA), SessionSummary(from: activeB)],
            requestStartedAt: now
        )
        #expect(store.session(id: "open-archive") != nil)
        #expect(Set(store.listProjectionSessions.map(\.id)) == Set(["active-a", "active-b"]))

        let activeABusy = makeTestSession(
            id: "active-a",
            workspaceId: "w1",
            status: .busy,
            createdAt: now.addingTimeInterval(-300),
            lastActivity: now.addingTimeInterval(10)
        )
        _ = store.applySummary(SessionSummary(from: activeABusy))
        #expect(Set(store.listProjectionSessions.map(\.id)) == Set(["active-a", "active-b"]))

        let activeBBusy = makeTestSession(
            id: "active-b",
            workspaceId: "w1",
            status: .busy,
            createdAt: now.addingTimeInterval(-200),
            lastActivity: now.addingTimeInterval(20)
        )
        store.applyWorkspaceRecentSnapshot(
            workspaceId: "w1",
            worktreeId: WorkspaceWorktree.mainId,
            summaries: [SessionSummary(from: activeABusy), SessionSummary(from: activeBBusy)],
            requestStartedAt: now
        )
        #expect(Set(store.listProjectionSessions.map(\.id)) == Set(["active-a", "active-b"]))

        store.remove(id: "active-b")
        #expect(store.listProjectionSessions.map(\.id) == ["active-a"])
        #expect(store.session(id: "open-archive") != nil)
    }

    @Test func recentWorkspaceSummaryProjectionDropsForeignAndNilWorkspaceRows() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        store.upsert(makeTestSession(id: "foreign-server-row", workspaceId: "w-studio", status: .ready, lastActivity: now.addingTimeInterval(-120)))
        store.upsert(makeTestSession(id: "missing-workspace-row", workspaceId: nil, status: .ready, lastActivity: now.addingTimeInterval(-60)))

        store.applyRecentWorkspaceSummaryProjection(
            workspaceIds: Set(["w-mini"]),
            summaries: [
                SessionSummary(from: makeTestSession(id: "mini-row", workspaceId: "w-mini", status: .ready, lastActivity: now))
            ],
            requestStartedAt: now
        )

        #expect(store.listProjectionSessions.map(\.id) == ["mini-row"])
    }

    @Test func recentWorkspaceSummaryProjectionClearsProjectionForAuthoritativeEmptyCatalog() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        var cached = SessionSummary(from: makeTestSession(id: "contaminated", workspaceId: "w-studio", status: .ready))
        cached.pendingAskCount = 2
        store.upsertManySummaries([cached])

        store.applyRecentWorkspaceSummaryProjection(
            workspaceIds: [],
            summaries: [],
            requestStartedAt: Date(timeIntervalSince1970: 1_700_100_000)
        )

        #expect(store.listProjectionSessions.isEmpty)
        #expect(store.listPendingAskCount(for: "contaminated") == 0)
        #expect(store.sessions.map(\.id) == ["contaminated"])
    }

    @Test func recentWorkspaceSummaryProjectionPreservesRecentOptimisticRows() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        let justCreated = now.addingTimeInterval(10)
        store.upsert(makeTestSession(id: "optimistic", workspaceId: "w1", status: .ready, createdAt: justCreated, lastActivity: justCreated))

        store.applyRecentWorkspaceSummaryProjection(
            workspaceIds: Set(["w1"]),
            summaries: [],
            requestStartedAt: now
        )

        #expect(store.listProjectionSessions.map(\.id) == ["optimistic"])
    }

    @Test func workspaceRecentSnapshotPreservesRecentOptimisticLocalRows() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        let justCreated = now.addingTimeInterval(10)
        store.upsert(makeTestSession(id: "optimistic", workspaceId: "w1", status: .ready, createdAt: justCreated, lastActivity: justCreated))

        store.applyWorkspaceRecentSnapshot(
            workspaceId: "w1",
            worktreeId: "main",
            summaries: [],
            requestStartedAt: now
        )

        #expect(store.sessions.map(\.id) == ["optimistic"])
    }

    @Test func workspaceRecentSnapshotDoesNotReaddDeletedSessionFromStaleResponse() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        store.upsert(makeTestSession(id: "ghost", workspaceId: "w1", status: .stopped, lastActivity: now))

        store.remove(id: "ghost")
        store.applyWorkspaceRecentSnapshot(
            workspaceId: "w1",
            worktreeId: "main",
            summaries: [SessionSummary(from: makeTestSession(id: "ghost", workspaceId: "w1", status: .stopped, lastActivity: now))],
            requestStartedAt: now
        )

        #expect(store.session(id: "ghost") == nil)
    }

    /// A session archived and restored is in the next list read, however soon after its deletion.
    @Test func aListAskedForAfterTheDeletionBringsTheSessionBack() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let session = makeTestSession(id: "back", workspaceId: "w1", status: .ready)
        store.upsert(session)
        store.remove(id: "back")
        store.applyRecentWorkspaceSummaryProjection(
            workspaceIds: ["w1"], summaries: [SessionSummary(from: session)], requestStartedAt: Date().addingTimeInterval(1)
        )
        #expect(store.listProjectionSessions.map(\.id) == ["back"])
    }

    /// An archived chat opened on this device before: its record, asked for again, names the chat and
    /// stays out of the lists.
    @Test func aRecordAskedForAfterTheDeletionStandsForItsChatOnly() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "kept", workspaceId: "w1", name: "Harvest"))
        store.remove(id: "kept")
        let archived = makeTestSession(id: "kept", workspaceId: "w1", name: "Harvest · Archived")

        store.upsertFetched(archived, askedAt: Date().addingTimeInterval(-60))
        #expect(store.session(id: "kept") == nil, "an answer from before the deletion stays refused")

        store.upsertFetched(archived, askedAt: Date().addingTimeInterval(1))
        #expect(store.session(id: "kept")?.name == "Harvest · Archived")
        #expect(store.listProjectionSessions.isEmpty)
    }

    @Test func summaryUpdateDoesNotReaddDeletedSession() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let session = makeTestSession(id: "ghost", workspaceId: "w1", status: .stopped)
        store.upsert(session)

        store.remove(id: "ghost")
        _ = store.applySummary(SessionSummary(from: session))

        #expect(store.session(id: "ghost") == nil)
    }

    @Test func serverSnapshotDoesNotReaddDeletedSession() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        let session = makeTestSession(id: "ghost", workspaceId: "w1", status: .stopped)
        store.upsert(session)

        store.remove(id: "ghost")
        store.applyServerSnapshot([session])

        #expect(store.session(id: "ghost") == nil)
    }

    // MARK: - Freshness

    @Test func freshnessPerServer() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.markSyncSucceeded()

        store.switchServer(to: "srv2")
        #expect(store.lastSuccessfulSyncAt == nil)

        store.switchServer(to: "srv1")
        #expect(store.lastSuccessfulSyncAt != nil)
    }

    @Test func syncLifecycle() {
        let store = SessionStore()
        store.switchServer(to: "srv1")

        store.markSyncStarted()
        #expect(store.isSyncing == true)

        store.markSyncSucceeded()
        #expect(store.isSyncing == false)
        #expect(store.lastSyncFailed == false)
        #expect(store.lastSuccessfulSyncAt != nil)
    }

    @Test func syncFailure() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.markSyncStarted()
        store.markSyncFailed()
        #expect(store.isSyncing == false)
        #expect(store.lastSyncFailed == true)
    }

    // MARK: - Convenience

    @Test func activeSessionLookup() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "s1"))
        store.activeSessionId = "s1"
        #expect(store.activeSession?.id == "s1")
    }

    @Test func workspaceIdForSession() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "s1", workspaceId: "w42"))
        #expect(store.workspaceId(for: "s1") == "w42")
        #expect(store.workspaceId(for: "missing") == nil)
    }

    @Test func sortByLastActivity() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "older", lastActivity: Date(timeIntervalSince1970: 100)))
        store.upsert(makeTestSession(id: "newer", lastActivity: Date(timeIntervalSince1970: 200)))
        store.sort()
        #expect(store.sessions[0].id == "newer")
    }
}

// MARK: - Seen tracking

@Suite("SessionStore Seen Tracking")
@MainActor
struct SessionStoreSeenTrackingTests {
    /// A finished session whose outcome began after the store launched, so this device has not seen it.
    private func finished(_ id: String, since offset: TimeInterval = 60) -> Session {
        makeTestSession(
            id: id,
            status: .ready,
            programStatus: ProgramStatus(state: .done, since: Date().addingTimeInterval(offset)),
            messageCount: 2,
            firstMessage: "go"
        )
    }

    private func status(_ id: String, in store: SessionStore) -> SessionStatusKind? {
        store.session(id: id).map {
            SessionStatusKind.resolve(session: $0, seenAt: store.seenAt(for: id))
        }
    }

    @Test func aFinishedSessionIsUnseenUntilItsChatOpens() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsertMany([finished("a"), finished("b")])
        #expect(status("a", in: store) == .done)

        store.activeSessionId = "a"

        // Opening one chat marks only that session seen.
        #expect(status("a", in: store) == .idle)
        #expect(status("b", in: store) == .done)
    }

    @Test func openingAThreadMarksEveryMemberSeen() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsertMany([finished("root"), finished("child-1"), finished("child-2"), finished("elsewhere")])

        store.markSeen(sessionIds: ["root", "child-1", "child-2"])

        #expect(["root", "child-1", "child-2"].allSatisfy { status($0, in: store) == .idle })
        #expect(status("elsewhere", in: store) == .done)
    }

    @Test func aResultThatArrivesWhileTheChatIsOpenStaysSeenAfterLeaving() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(makeTestSession(id: "a", status: .busy, programStatus: ProgramStatus(state: .working, since: Date())))
        store.setViewingSession("a")

        store.upsert(finished("a", since: 5))
        #expect(status("a", in: store) == .idle)

        store.setViewingSession(nil)
        #expect(status("a", in: store) == .idle)
    }

    @Test func aLaterOutcomeIsUnseenAgain() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(finished("a"))
        store.markSeen(sessionId: "a")
        #expect(status("a", in: store) == .idle)

        store.upsert(finished("a", since: 3_600))

        #expect(status("a", in: store) == .done)
    }

    @Test func outcomesFromBeforeLaunchCountAsSeen() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(finished("old", since: -3_600))

        #expect(status("old", in: store) == .idle)
    }

    @Test func seenStateIsPartitionedByServer() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        store.upsert(finished("s1"))
        store.markSeen(sessionId: "s1")
        store.switchServer(to: "srv2")
        store.upsert(finished("s1"))

        #expect(status("s1", in: store) == .done)
        store.switchServer(to: "srv1")
        #expect(status("s1", in: store) == .idle)
    }

    @Test func leavingTheHotListDoesNotForgetWhatWasSeen() {
        let store = SessionStore()
        store.switchServer(to: "srv1")
        var gone = finished("a")
        gone.workspaceId = "w1"
        store.upsert(gone)
        store.markSeen(sessionId: "a")
        #expect(status("a", in: store) == .idle)

        store.applyRecentWorkspaceSummaries(workspaceIds: ["w1"], summaries: [])
        #expect(store.session(id: "a") == nil)

        store.upsert(finished("a", since: 30))
        #expect(status("a", in: store) == .idle)
    }
}

@Suite("SessionStore Seen Persistence")
@MainActor
struct SessionStoreSeenPersistenceTests {
    private func storage() -> SessionSeenLedgerStorage {
        let suite = "SessionStoreSeenPersistenceTests.\(UUID().uuidString)"
        let defaults = testDefaults(suite: suite)
        defaults.removePersistentDomain(forName: suite)
        return SessionSeenLedgerStorage(defaults: defaults)
    }

    private func finished(_ id: String, at since: Date) -> Session {
        makeTestSession(
            id: id,
            status: .ready,
            programStatus: ProgramStatus(state: .done, since: since),
            messageCount: 2,
            firstMessage: "go"
        )
    }

    private func status(_ id: String, in store: SessionStore) -> SessionStatusKind? {
        store.session(id: id).map {
            SessionStatusKind.resolve(session: $0, seenAt: store.seenAt(for: id))
        }
    }

    /// The app relaunched: a new store over the same device storage.
    private func relaunch(_ storage: SessionSeenLedgerStorage, sessions: [Session]) -> SessionStore {
        let store = SessionStore(seenStorage: storage)
        store.switchServer(to: "srv1")
        store.upsertMany(sessions)
        return store
    }

    @Test func anUnopenedResultStaysDoneAcrossRelaunchUntilOpened() {
        let storage = storage()
        let firstLaunch = relaunch(storage, sessions: [])
        let result = Date().addingTimeInterval(60)
        firstLaunch.upsertMany([finished("unopened", at: result), finished("opened", at: result)])
        firstLaunch.markSeen(sessionId: "opened")

        let secondLaunch = relaunch(storage, sessions: [finished("unopened", at: result), finished("opened", at: result)])

        #expect(status("unopened", in: secondLaunch) == .done)
        #expect(status("opened", in: secondLaunch) == .idle)
    }

    @Test func resultsFromBeforeTheFirstLaunchStaySeenAfterRelaunch() {
        let storage = storage()
        _ = relaunch(storage, sessions: [])

        let later = relaunch(storage, sessions: [finished("old", at: Date().addingTimeInterval(-3_600))])

        #expect(status("old", in: later) == .idle)
    }
}

@Test func seenLedgerExpiryCountsOlderOutcomesSeenAndKeepsNewerWatermarks() {
    var ledger = SessionSeenLedger(baseline: Date(timeIntervalSince1970: 100))
    ledger.markSeen("old", at: Date(timeIntervalSince1970: 200))
    ledger.markSeen("recent", at: Date(timeIntervalSince1970: 900))

    ledger.expire(before: Date(timeIntervalSince1970: 500))

    #expect(ledger.seenAt(for: "old") == Date(timeIntervalSince1970: 500))
    #expect(ledger.seenAt(for: "never") == Date(timeIntervalSince1970: 500))
    #expect(ledger.seenAt(for: "recent") == Date(timeIntervalSince1970: 900))
}

@Test func seenLedgerForgetDropsTheWatermark() {
    let baseline = Date(timeIntervalSince1970: 100)
    var ledger = SessionSeenLedger(baseline: baseline)
    ledger.markSeen("a", at: Date(timeIntervalSince1970: 500))
    ledger.forget("a")
    #expect(ledger.seenAt(for: "a") == baseline)
}

// MARK: - Context summary clearing
