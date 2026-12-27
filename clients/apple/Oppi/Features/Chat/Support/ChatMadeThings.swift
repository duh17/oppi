import Foundation
import Observation

/// What one chat has made, as its server lists it now, and which of it came since somebody last looked.
@MainActor @Observable final class ChatMadeThings {
    private(set) var things: [ThingCard] = []
    private(set) var unseen: Set<String> = []      // links

    /// Whether an answer came since the last `clear`: the first answer marks all it has seen.
    @ObservationIgnored private var answered = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var server: String?
    @ObservationIgnored private var sessionId: String?

    /// Loads what the chat has made now on its server, `server` (its id): links to another one are left out. The caller must wait for the chat's unlock first, and call `clear()` when a
    /// lock comes over it. Without Roam's pages, or without a connection, there is nothing. A refusal is the answer
    /// "none"; a failure to reach the server leaves what was here.
    func load(_ sessionId: String, on server: String, api: APIClient?, offered: Bool) {
        guard offered, let api else {
            clear()
            return
        }
        if sessionId != self.sessionId || server != self.server {
            clear()
        }
        self.sessionId = sessionId
        self.server = server
        task?.cancel()
        task = Task { [weak self] in
            do {
                let rows = try await api.chatThings(sessionId)
                guard !Task.isCancelled, let self else { return }
                self.apply(rows.filter { $0.target?.server == server })
            } catch {
                guard !Task.isCancelled, let self, error is APIError else { return }
                self.none()
            }
        }
    }

    /// Every thing the server listed is now looked at.
    func markSeen() {
        unseen = []
    }

    /// Nothing here any more, and the next answer is the first.
    func clear() {
        task?.cancel()
        task = nil
        server = nil
        sessionId = nil
        none()
    }

    /// The server answered "none", or nothing was loaded: the next answer is the first.
    private func none() {
        things = []
        unseen = []
        answered = false
    }

    private func apply(_ rows: [ThingCard]) {
        let listed = Set(rows.map(\.link))
        if answered {
            let before = Set(things.map(\.link))
            unseen.formUnion(listed.subtracting(before))
            unseen.formIntersection(listed)
        } else {
            unseen = []
            answered = true
        }
        things = rows
    }
}
