import AppIntents
import Synchronization

/// Keeps the names Siri knows ("Talk to Coder in Oppi", and the workspace phrases) in step
/// with the saved Agents and workspaces.
///
/// The system reads phrase values from the entity queries' suggestions when the app calls
/// `updateAppShortcutParameters()`, and those reads ask every paired server. This is the one
/// place that calls it: `refresh()` at launch and when a server is paired or removed
/// (`OppiApp`, `ConnectionCoordinator`), and `saw(_:)` when an Agent differs from the last
/// read. Oppi keeps no Agent store, so every Agent list the app reads and every Agent it
/// creates, renames, or archives reports from `APIClient+Agents`.
final class AgentShortcutPhrases: Sendable {
    static let shared = AgentShortcutPhrases(update: { OppiShortcutsProvider.updateAppShortcutParameters() })

    /// One Agent as its server reported it.
    struct Sighting: Equatable, Sendable {
        let agentId: String
        let name: String
        let isActive: Bool
    }

    /// How long a finished read still answers: the system's calls for one refresh come
    /// milliseconds apart.
    static let shareWindow: Duration = .seconds(2)

    private struct SharedRead {
        let id: UInt64
        let task: Task<[AgentEntity], any Error>
        var finishedAt: ContinuousClock.Instant?
    }

    private struct State {
        /// Active Agent names by Agent id: the system's last read, plus changes reported since.
        /// Ids are random per server, so one id names one Agent across paired servers.
        var known: [String: String] = [:]
        /// Reads in progress. A read's own lists come through `APIClient` too; the read's
        /// result replaces `known`, so what it sees on the way asks for nothing.
        var reads = 0
        /// The read running or last finished, which the other calls of its refresh share.
        /// Asking for a refresh clears it, so the refresh reads the servers again.
        var lastRead: SharedRead?
        var nextReadId: UInt64 = 0
    }

    private let state = Mutex(State())
    private let update: @Sendable () -> Void
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        update: @escaping @Sendable () -> Void,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.update = update
        self.now = now
    }

    /// Runs the read the system makes for its phrases and the Shortcuts Agent picker; what it
    /// returns is what the system now holds. For one refresh the system calls once per Agent
    /// phrase, one call after another, and each read asks every paired server: a read that is
    /// running or finished within `shareWindow` answers them all. A locked Oppi returns no
    /// Agents, so the first Agent the app sees after unlock asks the system to read again.
    func read(_ list: @escaping @Sendable () async throws -> [AgentEntity]) async throws -> [AgentEntity] {
        let task = state.withLock { state in
            if let last = state.lastRead,
               last.finishedAt.map({ now() - $0 < Self.shareWindow }) ?? true {
                return last.task
            }
            state.reads += 1
            state.nextReadId += 1
            let id = state.nextReadId
            // Its first touch of `state` waits for this lock, so `lastRead` is set before it ends.
            let task = Task { try await self.run(id: id, list) }
            state.lastRead = SharedRead(id: id, task: task)
            return task
        }
        return try await task.value
    }

    private func run(
        id: UInt64,
        _ list: @Sendable () async throws -> [AgentEntity]
    ) async throws -> [AgentEntity] {
        defer {
            state.withLock { state in
                state.reads -= 1
                // A refresh asked for while this ran has its own read, which stays shared.
                if state.lastRead?.id == id {
                    state.lastRead?.finishedAt = now()
                }
            }
        }
        let agents = try await list()
        state.withLock {
            $0.known = Dictionary(agents.map { ($0.agentId, $0.name) }) { first, _ in first }
        }
        return agents
    }

    /// Agents the app read or changed on one server. Asks the system to read again when an
    /// active Agent is new or renamed, or a known one is archived. An Agent archived elsewhere
    /// and only missing from a later list stays until the next launch's read.
    func saw(_ agents: [Sighting]) {
        let changed = state.withLock { state -> Bool in
            var changed = false
            for agent in agents {
                if agent.isActive {
                    if state.known[agent.agentId] != agent.name {
                        state.known[agent.agentId] = agent.name
                        changed = true
                    }
                } else if state.known.removeValue(forKey: agent.agentId) != nil {
                    changed = true
                }
            }
            guard changed, state.reads == 0 else { return false }
            state.lastRead = nil
            return true
        }
        if changed {
            update()
        }
    }

    /// Asks the system to read every name again: at launch, and when a server is paired or
    /// removed, so its Agents and workspaces join or leave the phrases.
    func refresh() {
        state.withLock { $0.lastRead = nil }
        update()
    }
}

extension AgentShortcutPhrases.Sighting {
    init(_ agent: AgentDefinitionSummary) {
        self.init(agentId: agent.id, name: agent.name, isActive: agent.status == .active)
    }

    init(_ agent: StoredAgentDefinition) {
        self.init(agentId: agent.id, name: agent.name, isActive: agent.status == .active)
    }
}
