import Foundation

// Finding a session across the paired servers: from what is cached, then from the
// servers that may hold it (`GET /sessions/:id`).
extension ConnectionCoordinator {
    struct SessionLookupResult {
        let serverId: String
        let connection: ServerConnection
    }

    /// How `lookupSession` ended.
    enum SessionLookup {
        case found(SessionLookupResult)
        /// Every server asked answered, and none has the session.
        case notFound
        /// A server could not be asked, or failed, so the session may still exist.
        case unreachable
    }

    /// Find a session by ID across all servers.
    func findSession(id: String) -> SessionLookupResult? {
        for (serverId, conn) in connections where conn.sessionStore.session(id: id) != nil {
            return SessionLookupResult(serverId: serverId, connection: conn)
        }
        return nil
    }

    /// Resolve a deep-linked session from cache, then from hinted-server HTTP.
    /// Servers to try for `GET /sessions/:id` when the row is not cached.
    /// Active server first, then any server that already has this ask in memory.
    /// Do not probe the rest of the pairing list on the tap path.
    func findOrFetchSession(id: String) async -> SessionLookupResult? {
        if case .found(let result) = await lookupSession(id: id) { return result }
        return nil
    }

    /// `findOrFetchSession` that tells a session no server has from a server that did not answer.
    func lookupSession(id: String) async -> SessionLookup {
        if let found = findSession(id: id) {
            return .found(found)
        }

        let hintedServerIds = SessionDeepLinkSessionResolution.fetchServerIds(
            activeServerId: activeServerId,
            serverIdsWithPendingAsk: connections.compactMap { serverId, connection in
                connection.askRequestStore.hasPending(for: id) ? serverId : nil
            }
        )

        var couldNotAsk = false
        for serverId in hintedServerIds where connections[serverId] != nil {
            switch await fetchSession(id: id, on: serverId) {
            case .found(let result): return .found(result)
            case .notFound: continue
            case .unreachable: couldNotAsk = true
            }
        }

        return couldNotAsk ? .unreachable : .notFound
    }

    /// `lookupSession` on one named server only, for a pane entry, which
    /// names the server its session lives on: another server's answer says
    /// nothing about it.
    func lookupSession(id: String, on serverId: String) async -> SessionLookup {
        if let connection = connections[serverId], connection.sessionStore.session(id: id) != nil {
            return .found(SessionLookupResult(serverId: serverId, connection: connection))
        }
        return await fetchSession(id: id, on: serverId)
    }

    /// `GET /sessions/:id` on one server; a found record lands in its store.
    private func fetchSession(id: String, on serverId: String, asksAgain: Bool = true) async -> SessionLookup {
        let askedAt = Date()
        do {
            let session: Session
            let connection: ServerConnection
            if let fetchHook = _getSessionRecordForTesting {
                guard let existing = connections[serverId] else { return .unreachable }
                connection = existing
                session = try await fetchHook(serverId, id)
            } else if let api = await apiClientReady(for: serverId), let ready = connections[serverId] {
                connection = ready
                session = try await api.getSessionRecord(sessionId: id)
            } else {
                return .unreachable
            }
            // As in `ServerConnection.loadSessionRecord`: asked once more, and only once.
            guard connection.sessionStore.upsertFetched(session, askedAt: askedAt) else {
                return asksAgain ? await fetchSession(id: id, on: serverId, asksAgain: false) : .unreachable
            }
            return .found(SessionLookupResult(serverId: serverId, connection: connection))
        } catch {
            if case APIError.server(let status, _) = error, status == 404 { return .notFound }
            if case APIError.codedServer(let status, _, _) = error, status == 404 { return .notFound }
            return .unreachable
        }
    }
}

/// Servers to try for an `oppi://session/<id>` URL that names no server.
/// Active server first, then any server that already has this ask in memory.
/// Do not probe the rest of the pairing list on the tap path.
enum SessionDeepLinkSessionResolution {
    static func fetchServerIds(
        activeServerId: String?,
        serverIdsWithPendingAsk: [String]
    ) -> [String] {
        var ids: [String] = []
        if let activeServerId, !activeServerId.isEmpty {
            ids.append(activeServerId)
        }
        for serverId in serverIdsWithPendingAsk where !ids.contains(serverId) {
            ids.append(serverId)
        }
        return ids
    }
}
