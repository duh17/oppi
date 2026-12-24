import UIKit

/// Stop, Resume, Dismiss, Rename, Archive, and Delete from a session list, sent
/// to the session's server on `scope`. A failed request reports the list's alert message.
@MainActor
enum SessionListLifecycle {
    /// Stops or resumes the session and stores the server's answer. False
    /// when nothing was sent (no client) or the request failed.
    @discardableResult
    static func setRunning(
        _ running: Bool,
        _ session: Session,
        scope: SessionRouteScope,
        connection: ServerConnection,
        onError: (String) -> Void
    ) async -> Bool {
        guard let api = connection.apiClient else { return false }
        do {
            let updated = running
                ? try await api.resumeSession(scope: scope, sessionId: session.id)
                : try await api.stopSession(scope: scope, sessionId: session.id)
            connection.sessionStore.upsert(updated)
            return true
        } catch {
            onError("\(running ? "Resume" : "Stop") failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Dismisses the error the session stopped on and stores the server's answer, so the row leaves
    /// Your Turn for its stopped fold.
    static func dismiss(_ session: Session, connection: ServerConnection, onError: (String) -> Void) async {
        guard let api = connection.apiClient else { return }
        do {
            connection.sessionStore.upsert(try await api.dismissSession(sessionId: session.id))
        } catch {
            onError("Dismiss failed: \(error.localizedDescription)")
        }
    }

    /// A row's Rename (`SessionListRowActions.rename`); nil on a server that keeps no places or
    /// does not run `set_session_name`.
    static func renameAction(
        _ session: Session,
        connection: ServerConnection?,
        from presenter: UIViewController?,
        onError: @escaping @MainActor (String) -> Void
    ) -> (() -> Void)? {
        guard let connection, connection.hasPlaces,
              connection.runsSessionCommand("set_session_name"),
              let scope = session.routeScope ?? connection.sessionStore.routeScope(for: session.id) else {
            return nil
        }
        return { [weak presenter] in
            guard let presenter else { return }
            let currentName = connection.sessionStore.session(id: session.id)?.name ?? session.name ?? ""
            ChatViewController.presentRenameAlert(currentName: currentName, from: presenter) { rawName in
                Task { await rename(session, to: rawName, scope: scope, connection: connection, onError: onError) }
            }
        }
    }

    /// Shows the new name at once, and takes the old one back when the server refuses it.
    static func rename(
        _ session: Session,
        to rawName: String,
        scope: SessionRouteScope,
        connection: ServerConnection,
        onError: @MainActor (String) -> Void
    ) async {
        guard let normalized = ChatActionHandler.normalizeSessionName(rawName) else { return }
        let existing = connection.sessionStore.session(id: session.id)
        let previousName = existing?.name
        if var optimistic = existing {
            optimistic.name = normalized
            connection.sessionStore.upsert(optimistic)
        }
        do {
            try await connection.setSessionName(normalized, sessionId: session.id, routeScope: scope)
        } catch {
            if var rollback = connection.sessionStore.session(id: session.id) {
                rollback.name = previousName
                connection.sessionStore.upsert(rollback)
            }
            onError(String(localized: "Rename failed: \(error.localizedDescription)"))
        }
    }

    /// A row's Archive (`SessionListRowActions.archive`); nil on a server that keeps no places.
    static func archiveAction(
        _ session: Session, connection: ServerConnection?, onError: @escaping (String) -> Void
    ) -> (() -> Void)? {
        guard let connection, connection.hasPlaces else { return nil }
        return { Task { await archive(session, connection: connection, onError: onError) } }
    }

    /// Archives the session: a server that keeps sessions in places archives what it is asked to
    /// delete, and restores it there, so this device keeps its draft, lock and cached timeline.
    private static func archive(_ session: Session, connection: ServerConnection, onError: (String) -> Void) async {
        guard let api = connection.apiClient, let scope = session.routeScope else { return }
        do {
            try await api.deleteSession(scope: scope, sessionId: session.id)
            connection.sessionStore.remove(id: session.id)
            if let serverId = connection.currentServerId {
                connection.forgetDeletedSession(session.id, record: session, serverId: serverId)
            }
        } catch {
            onError(String(localized: "Archive failed: \(error.localizedDescription)"))
        }
    }

    /// Deletes the session on the server. The list, this device's cached
    /// timeline, its lock, and its draft go only once the server no longer
    /// has it (deleted, or already gone: 404); a refused delete keeps all of
    /// them and reports the failure. True when the server no longer has it.
    @discardableResult
    static func delete(
        _ session: Session,
        scope: SessionRouteScope,
        serverId: String,
        connection: ServerConnection,
        drafts: ComposerDraftStore,
        onError: (String) -> Void
    ) async -> Bool {
        guard let api = connection.apiClient else { return false }
        do {
            try await api.deleteSession(scope: scope, sessionId: session.id)
        } catch let apiError as APIError {
            guard case .server(let status, _) = apiError, status == 404 else {
                onError("Delete failed: \(apiError.localizedDescription)")
                return false
            }
        } catch {
            onError("Delete failed: \(error.localizedDescription)")
            return false
        }
        connection.removeSession(session.id)
        await connection.forgetDeletedSession(session.id, record: session, serverId: serverId).value
        drafts.clearDraft(serverID: serverId, workspaceID: scope.composerDraftScopeID, sessionID: session.id)
        return true
    }
}
