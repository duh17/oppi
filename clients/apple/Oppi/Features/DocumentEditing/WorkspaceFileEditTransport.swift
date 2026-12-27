import Foundation

/// Read and write seams for one document. The live adapter calls
/// `GET`/`PUT /files/current` with the owner's origin (`workspace`, `skill`,
/// `pi`, or `host`), and resolves which owner a file a reader reached has; a
/// record's prompt has its own route. Tests supply scripted closures.
struct WorkspaceFileEditTransport: Sendable {
    var read: @Sendable (WorkspaceFileEditIdentity) async -> WorkspaceFileReadOutcome
    var write: @Sendable (
        WorkspaceFileEditIdentity,
        Data,
        WorkspaceFileWriteCondition
    ) async -> WorkspaceFileWriteOutcome
    /// Who edits the file read at a location. A record's prompt never asks.
    var resolve: @Sendable (FileEditLocation) async -> FileEditResolution = { _ in .unresolved }
}

extension WorkspaceFileEditTransport {
    /// `/files/current` through the owner's current client, read at each read,
    /// write and resolve: a client arriving later, or one a route change
    /// installs while an editor is open, serves the session's next request.
    static func api(current: @escaping @MainActor @Sendable () -> APIClient?) -> WorkspaceFileEditTransport {
        WorkspaceFileEditTransport(
            read: { identity in
                guard let api = await MainActor.run(body: current) else { return .failed }
                return await api.readFileForEditingOutcome(identity)
            },
            write: { identity, bytes, condition in
                guard let api = await MainActor.run(body: current) else { return .notSent }
                return await api.writeEditedFile(identity, bytes: bytes, condition: condition)
            },
            resolve: { location in
                guard let api = await MainActor.run(body: current) else { return .unresolved }
                return await api.resolveFileForEditing(location)
            }
        )
    }
}
