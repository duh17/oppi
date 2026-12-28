import Foundation
import Observation

/// What one chat has made, as its server lists it now, and which of it came since somebody last looked. A kind of view
/// the chat did not have before counts the same way.
@MainActor @Observable final class ChatMadeThings {
    /// Something nobody has looked at yet, as "+" shows it.
    struct News: Equatable {
        /// Its link, or the view's id.
        let id: String
        let panel: ChatPanel
        let title: String
        let symbol: String
        let kind: String
    }

    private(set) var things: [ThingCard] = []
    private(set) var unseen: Set<String> = []      // links
    private(set) var views: [PluginScreenSidebarEntry] = []
    private(set) var unseenViews: Set<String> = []

    /// What is new, the views first.
    var news: [News] {
        views.filter { unseenViews.contains($0.id) }.map {
            News(id: $0.id, panel: .panel($0.id), title: $0.title, symbol: $0.icon, kind: String(localized: "View"))
        } + things.compactMap { thing in
            guard unseen.contains(thing.link), let target = thing.target else { return nil }
            return News(id: thing.link, panel: .thing(target.id), title: thing.title, symbol: thing.symbol, kind: thing.type)
        }
    }

    /// What came while the chat was here, for the one motion each has. Reading it takes it.
    func takeArrivals() -> [News] {
        guard !arrived.isEmpty else { return [] }
        defer { arrived = [] }
        return news.filter { arrived.contains($0.id) }
    }

    @ObservationIgnored private var arrived: Set<String> = []
    /// Every view the chat was seen to have; nil before its server said.
    @ObservationIgnored private var knownViews: Set<String>?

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

    /// The views the server offers this chat now. The first list is what there was.
    func list(views now: [PluginScreenSidebarEntry]) {
        let ids = Set(now.map(\.id))
        if let knownViews {
            let new = ids.subtracting(knownViews)
            if !new.isEmpty {
                unseenViews.formUnion(new)
                arrived.formUnion(new)
            }
        }
        knownViews = (knownViews ?? []).union(ids)
        if views != now { views = now }
    }

    /// Every thing the server listed is now looked at.
    func markSeen() {
        unseen = []
        unseenViews = []
        arrived = []
    }

    /// Somebody looked at this one.
    func markSeen(_ news: News) {
        unseen.remove(news.id)
        unseenViews.remove(news.id)
    }

    /// Nothing here any more, and the next answer is the first.
    func clear() {
        task?.cancel()
        task = nil
        server = nil
        sessionId = nil
        views = []
        unseenViews = []
        knownViews = nil
        none()
    }

    /// The server answered "none", or nothing was loaded: the next answer is the first.
    private func none() {
        things = []
        unseen = []
        answered = false
        arrived.formIntersection(unseenViews)
    }

    private func apply(_ rows: [ThingCard]) {
        let listed = Set(rows.map(\.link))
        if answered {
            let before = Set(things.map(\.link))
            unseen.formUnion(listed.subtracting(before))
            arrived.formUnion(listed.subtracting(before))
            unseen.formIntersection(listed)
        } else {
            unseen = []
            answered = true
        }
        things = rows
    }
}
