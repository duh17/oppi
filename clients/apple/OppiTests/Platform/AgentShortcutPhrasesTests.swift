import Foundation
import Synchronization
import Testing
@testable import Oppi

@Suite("AgentShortcutPhrases")
struct AgentShortcutPhrasesTests {
    @Test func asksAgainOnlyWhenAnAgentIsNewRenamedOrArchived() async throws {
        let updates = UpdateCount()
        let phrases = AgentShortcutPhrases(update: updates.record)
        _ = try await phrases.read { [entity("coder", "Coder")] }

        phrases.saw([active("coder", "Coder")])
        #expect(updates.value == 0, "an Agent the system holds")

        phrases.saw([active("coder", "Coder"), active("reviewer", "Reviewer")])
        #expect(updates.value == 1, "a new Agent")
        phrases.saw([active("reviewer", "Reviewer")])
        #expect(updates.value == 1, "already reported")

        phrases.saw([active("coder", "Builder")])
        #expect(updates.value == 2, "a rename")

        phrases.saw([archived("coder", "Builder")])
        #expect(updates.value == 3, "an archived Agent the system holds")
        phrases.saw([archived("coder", "Builder"), archived("old", "Old")])
        #expect(updates.value == 3, "archived Agents the system no longer holds")
    }

    /// The system's read lists every server through `APIClient.listAgents`, which reports
    /// each list here; the read's result is what the system holds afterwards.
    @Test func aReadAsksForNothingAndReplacesWhatTheSystemHolds() async throws {
        let updates = UpdateCount()
        let phrases = AgentShortcutPhrases(update: updates.record)
        phrases.saw([active("coder", "Coder"), active("reviewer", "Reviewer")])
        #expect(updates.value == 1)

        let listed = try await phrases.read {
            phrases.saw([active("coder", "Coder"), active("writer", "Writer")])
            // The server with Reviewer did not answer.
            return [entity("coder", "Coder"), entity("writer", "Writer")]
        }
        #expect(listed.map(\.agentId) == ["coder", "writer"])
        #expect(updates.value == 1, "sightings during a read")

        phrases.saw([active("coder", "Coder"), active("writer", "Writer")])
        #expect(updates.value == 1)
        phrases.saw([active("reviewer", "Reviewer")])
        #expect(updates.value == 2, "an Agent the read missed")
    }

    /// A locked Oppi lists no Agents to the system, so the first list after unlock restores them.
    @Test func anEmptyReadMakesTheNextListAskAgain() async throws {
        let updates = UpdateCount()
        let clock = TestClock()
        let phrases = AgentShortcutPhrases(update: updates.record, now: clock.now)
        _ = try await phrases.read { [entity("coder", "Coder")] }
        clock.advance(by: .seconds(60))
        _ = try await phrases.read { [] }

        phrases.saw([active("coder", "Coder")])
        #expect(updates.value == 1)
    }

    @Test func aFailedReadKeepsWhatTheSystemHeldAndEndsTheRead() async throws {
        struct Unreachable: Error {}
        let updates = UpdateCount()
        let clock = TestClock()
        let phrases = AgentShortcutPhrases(update: updates.record, now: clock.now)
        _ = try await phrases.read { [entity("coder", "Coder")] }
        clock.advance(by: .seconds(60))

        await #expect(throws: Unreachable.self) {
            _ = try await phrases.read { throw Unreachable() }
        }

        phrases.saw([active("coder", "Coder")])
        #expect(updates.value == 0)
        phrases.saw([active("reviewer", "Reviewer")])
        #expect(updates.value == 1, "the read is over, so a new Agent asks")
    }

    /// The system calls the query once per Agent phrase, back to back, for one refresh.
    @Test func oneRefreshListsTheServersOnce() async throws {
        let lists = UpdateCount()
        let clock = TestClock()
        let phrases = AgentShortcutPhrases(update: {}, now: clock.now)
        let list: @Sendable () async throws -> [AgentEntity] = {
            lists.record()
            return [entity("coder", "Coder")]
        }

        for _ in 0..<4 {
            let agents = try await phrases.read(list)
            #expect(agents.map(\.agentId) == ["coder"])
            clock.advance(by: .milliseconds(20))
        }
        #expect(lists.value == 1)

        clock.advance(by: AgentShortcutPhrases.shareWindow)
        _ = try await phrases.read(list)
        #expect(lists.value == 2, "a later refresh lists again")
    }

    @Test func aCallDuringARunningReadWaitsForIt() async throws {
        let lists = GatedLists()
        let clock = TestClock()
        let phrases = AgentShortcutPhrases(update: {}, now: clock.now)
        let list = lists.list(returning: [entity("coder", "Coder")])

        let first = Task { try await phrases.read(list) }
        try await lists.waitForCalls(1)
        clock.advance(by: .seconds(60))
        let second = Task { try await phrases.read(list) }
        lists.open(1)

        let firstAgents = try await first.value
        let secondAgents = try await second.value
        #expect(firstAgents.map(\.agentId) == ["coder"])
        #expect(secondAgents.map(\.agentId) == ["coder"])
        #expect(lists.calls == 1)
    }

    /// A change seen just after a read asks for a refresh, which must list the servers again
    /// rather than answer with the read from before the change.
    @Test func aRefreshAfterAChangeListsTheServersAgain() async throws {
        let updates = UpdateCount()
        let server = AgentServer(agentId: "reviewer", name: "Reviewer")
        let phrases = AgentShortcutPhrases(update: updates.record)
        _ = try await phrases.read(server.list)

        server.rename("Writer")
        phrases.saw([active("reviewer", "Writer")])
        #expect(updates.value == 1)
        let agents = try await phrases.read(server.list)

        #expect(agents.map(\.name) == ["Writer"])
        #expect(server.calls == 2)
    }

    /// A server paired or removed while a read runs gets a read of its own, and calls made
    /// while that newer read runs join it, even after the older read ends.
    @Test func aRefreshDuringARunningReadStartsAnotherThatLaterCallsJoin() async throws {
        let lists = GatedLists()
        let updates = UpdateCount()
        let clock = TestClock()
        let phrases = AgentShortcutPhrases(update: updates.record, now: clock.now)
        let list = lists.list(returning: [entity("coder", "Coder")])

        let before = Task { try await phrases.read(list) }
        try await lists.waitForCalls(1)
        phrases.refresh()
        #expect(updates.value == 1)
        let after = Task { try await phrases.read(list) }
        try await lists.waitForCalls(2)

        lists.open(1)
        _ = try await before.value
        clock.advance(by: .seconds(60))
        // A third read, if one wrongly starts, must not hang the test.
        lists.open(3)
        let joining = Task { try await phrases.read(list) }
        try await Task.sleep(for: .milliseconds(100))
        lists.open(2)
        _ = try await after.value
        _ = try await joining.value

        #expect(lists.calls == 2)
    }

    private func active(_ id: String, _ name: String) -> AgentShortcutPhrases.Sighting {
        .init(agentId: id, name: name, isActive: true)
    }

    private func archived(_ id: String, _ name: String) -> AgentShortcutPhrases.Sighting {
        .init(agentId: id, name: name, isActive: false)
    }

    private func entity(_ id: String, _ name: String) -> AgentEntity {
        AgentEntity(serverId: "studio", agentId: id, name: name, serverName: "Studio", showsServerSubtitle: false)
    }
}

private final class UpdateCount: Sendable {
    private let count = Mutex(0)

    var value: Int { count.withLock { $0 } }

    @Sendable func record() {
        count.withLock { $0 += 1 }
    }
}

/// Lists that each wait until the test opens their call number (1 is the first call).
private final class GatedLists: Sendable {
    private let state = Mutex((calls: 0, opened: Set<Int>()))

    var calls: Int { state.withLock { $0.calls } }

    func open(_ call: Int) {
        state.withLock { _ = $0.opened.insert(call) }
    }

    func waitForCalls(_ count: Int) async throws {
        while calls < count { try await Task.sleep(for: .milliseconds(5)) }
    }

    func list(returning agents: [AgentEntity]) -> @Sendable () async throws -> [AgentEntity] {
        { [self] in
            let call = state.withLock { state in
                state.calls += 1
                return state.calls
            }
            while !state.withLock({ $0.opened.contains(call) }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            return agents
        }
    }
}

/// One server's single Agent, which the test can rename.
private final class AgentServer: Sendable {
    private let agentId: String
    private let state: Mutex<(name: String, calls: Int)>

    init(agentId: String, name: String) {
        self.agentId = agentId
        state = Mutex((name: name, calls: 0))
    }

    var calls: Int { state.withLock { $0.calls } }

    func rename(_ name: String) {
        state.withLock { $0.name = name }
    }

    @Sendable func list() async throws -> [AgentEntity] {
        let name = state.withLock { state in
            state.calls += 1
            return state.name
        }
        return [AgentEntity(serverId: "studio", agentId: agentId, name: name, serverName: "Studio", showsServerSubtitle: false)]
    }
}

private final class TestClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)

    @Sendable func now() -> ContinuousClock.Instant {
        instant.withLock { $0 }
    }

    func advance(by duration: Duration) {
        instant.withLock { $0 += duration }
    }
}

@Suite("AgentEntityQuery suggestions")
struct AgentEntityQuerySuggestionsTests {
    /// What Siri's Agent phrases and the Shortcuts Agent picker list.
    @Test func activeAgentsLastPickFirstThenByNameWithSameNamesInPairingOrder() throws {
        let studio = try server("Studio", order: 0)
        let laptop = try server("Laptop", order: 1)
        let lists = [
            IntentPairedServerCatalog.Entry(server: studio, value: [
                agent("c1", "Coder"),
                agent("gone", "Archived", status: .archived),
                agent("r1", "Reviewer"),
            ]),
            IntentPairedServerCatalog.Entry(server: laptop, value: [
                agent("c2", "Coder"),
                agent("a1", "Assistant"),
            ]),
        ]

        let suggestions = AgentEntityQuery.suggestions(from: lists, pairedServerCount: 2, lastAgentId: "r1")

        #expect(suggestions.map(\.name) == ["Reviewer", "Assistant", "Coder", "Coder"])
        #expect(suggestions.map(\.serverName) == ["Studio", "Laptop", "Studio", "Laptop"])
        #expect(suggestions.map(\.showsServerSubtitle) == [true, true, true, true])
        #expect(suggestions.map(\.id) == [
            ServerScopedEntityID.encode(serverId: studio.id, itemId: "r1"),
            ServerScopedEntityID.encode(serverId: laptop.id, itemId: "a1"),
            ServerScopedEntityID.encode(serverId: studio.id, itemId: "c1"),
            ServerScopedEntityID.encode(serverId: laptop.id, itemId: "c2"),
        ])

        // The last pick wins a shared name over pairing order.
        let lastPickOnLaptop = AgentEntityQuery.suggestions(from: lists, pairedServerCount: 2, lastAgentId: "c2")
        #expect(lastPickOnLaptop.map(\.name) == ["Coder", "Assistant", "Coder", "Reviewer"])
        #expect(lastPickOnLaptop.map(\.serverName) == ["Laptop", "Laptop", "Studio", "Studio"])
    }

    /// One reachable server of two still names its server; one paired server names none.
    @Test func serverSubtitleFollowsPairedServersNotReachableOnes() throws {
        let studio = try server("Studio", order: 0)
        let lists = [IntentPairedServerCatalog.Entry(server: studio, value: [agent("c1", "Coder")])]

        #expect(AgentEntityQuery.suggestions(from: lists, pairedServerCount: 2, lastAgentId: nil)
            .map(\.showsServerSubtitle) == [true])
        #expect(AgentEntityQuery.suggestions(from: lists, pairedServerCount: 1, lastAgentId: nil)
            .map(\.showsServerSubtitle) == [false])
    }

    private func server(_ name: String, order: Int) throws -> PairedServer {
        try #require(PairedServer(
            from: makeTestCredentials(host: name.lowercased(), name: name, fingerprint: "sha256:\(name)"),
            sortOrder: order
        ))
    }

    private func agent(
        _ id: String,
        _ name: String,
        status: AgentDefinitionStatus = .active
    ) -> AgentDefinitionSummary {
        AgentDefinitionSummary(
            id: id,
            name: name,
            icon: .defaultValue,
            status: status,
            version: 1,
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1)
        )
    }
}

@Suite("Siri list time limit")
struct IntentListTimeLimitTests {
    /// One paired server that does not answer must not hold a refresh of Siri's phrases.
    @Test func aServerThatDoesNotAnswerIsSkippedAtTheLimit() async throws {
        let started = ContinuousClock.now
        await #expect(throws: URLError(.timedOut)) {
            _ = try await IntentPairedServerCatalog.answer(within: .milliseconds(50)) {
                try await Task.sleep(for: .seconds(30))
                return 1
            }
        }
        #expect(ContinuousClock.now - started < .seconds(5))

        let answered = try await IntentPairedServerCatalog.answer(within: .seconds(5)) { 7 }
        #expect(answered == 7)
    }
}
