import UIKit

/// The screen for a file on a server's host that a page links to by absolute path (a plugin
/// page's file row, a Skill's file). The server names who edits the file
/// (`resolveFileForEditing`): a Skill's own file opens in the Skill file viewer, with its editor,
/// review comments and Edit with Session; any other host file opens in the shared file viewer,
/// read-only or with the editor of the file's owner as the server allows. `sourceSessionId` is
/// the chat the page belongs to: that file's selected-text comments go to its next message. `lock` is what
/// the page showed the file of.
@MainActor
enum HostFileScreen {
    static func make(
        path: String,
        connection: ServerConnection,
        root: AppRootEnvironment,
        sourceSessionId: String? = nil,
        lock: ScopedLockTarget? = nil
    ) async -> UIViewController? {
        guard let serverId = connection.currentServerId else { return nil }
        if let api = connection.apiClient,
           case .editable(let identity, _, _) = await api.resolveFileForEditing(
               FileEditLocation(serverId: serverId, origin: .host, path: path)
           ),
           case .skill(let skillId) = identity.owner {
            return ServerSkillFileViewController(
                target: ServerSkillFileNavTarget(serverId: serverId, resourceId: skillId, path: identity.path),
                root: root,
                connection: connection
            )
        }
        var target = WorkspaceLinkedFileNavTarget.hostFile(serverId: serverId, workspaceId: "", path: path, sourceSessionId: sourceSessionId)
        target.lock = lock
        return WorkspaceLinkedFileViewController(target: target, root: root)
    }
}
