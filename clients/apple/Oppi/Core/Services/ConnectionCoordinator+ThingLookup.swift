import Foundation

/// What one server said of a thing asked by its id.
enum ThingLookup: Equatable, Sendable {
    case found(ServerThing)
    /// It is gone, or this person may not see it: the server says the same of both.
    case notFound
    /// The server has things in its places, and its Oppi is from before links to them (`capabilities.things`).
    case older
    case unreachable
}

extension ConnectionCoordinator {
    /// `GET /things/<id>` on one server. Its home is known from then on (`ThingHomes`), so its lock is.
    func lookupThing(_ id: String, on serverId: String) async -> ThingLookup {
        guard let api = await apiClientReady(for: serverId) else { return .unreachable }
        if let answer = withoutThings(serverId) { return answer }
        do {
            let thing = try await api.thing(id)
            ThingHomes.shared.learn(thing, id: id, on: serverId)
            return .found(thing)
        } catch {
            guard ServerConnection.isNotFoundError(error) else { return .unreachable }
            // A server that had not said what it offers yet may be one that knows no such address.
            return withoutThings(serverId) ?? .notFound
        }
    }

    /// The answer of a server that said it knows no such address. One without places has no things, and no
    /// update brings any.
    private func withoutThings(_ serverId: String) -> ThingLookup? {
        guard let capabilities = connection(for: serverId)?.serverCapabilities, !capabilities.offersThings else { return nil }
        return capabilities.hasPlaces ? .older : .notFound
    }

    /// The same on every paired server at once, for a link that names none.
    func lookupThing(_ id: String) async -> [String: ThingLookup] {
        await withTaskGroup(of: (String, ThingLookup).self) { group in
            for server in serverStore.servers {
                group.addTask { await (server.id, self.lookupThing(id, on: server.id)) }
            }
            var answers: [String: ThingLookup] = [:]
            for await (serverId, answer) in group { answers[serverId] = answer }
            return answers
        }
    }
}
