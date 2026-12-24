import Foundation

/// The session behind every guided entry (the Oppi bars, Create with Oppi, Edit with
/// Session): an ordinary session through `POST /workspaces/:id/sessions`, on the server's
/// default engine, as any create that names none. No session type or route of its own.
///
/// It runs in a host workspace, because what it changes is on the host: Oppi's records through
/// the `oppi` CLI, or a file there. A server that keeps its own places (Pi Roam) has schedules of
/// its own, which the `oppi` CLI doesn't reach: there the session proposes the change with that
/// Pi's tools, and nothing but schedules is offered (`offers`). A server with none gets one, named Home
/// (`homeWorkspace`). The session has the workspace's normal permissions; nothing
/// confirms its changes beyond what it asks itself. Its first message is the person's request after a prompt
/// that names what to create or change and how; a reader's staged comments go with that
/// message as context items, as the chat sends them.
@MainActor
enum EditWithSession {
    /// One start, frozen before its first attempt: a retry sends the same request, and `key`
    /// makes the server hand back the session the first attempt made, not a second one.
    struct Request {
        let workspaceId: String
        let name: String
        let model: String?
        let thinking: ThinkingLevel
        let text: String
        let context: [PromptContextItem]
        /// The create's idempotency key and the first message's turn id.
        let key: String
    }

    /// Whether `domain` can be created or changed by a session on this server. One that keeps its
    /// own places has no Agents, workspaces, themes, Skills or extensions of Oppi's to change.
    static func offers(_ domain: ControlSessionDomain, on connection: ServerConnection) -> Bool {
        !connection.hasPlaces || domain == .schedules
    }

    /// Creates the session and sends its first message; returns the session as the server
    /// then has it. A failure after the create leaves a session the same request resumes.
    ///
    /// A server that keeps its own places takes the message in the create, so one request makes
    /// the session and sends it, or fails and leaves none. It takes no comments beside the message:
    /// they go in its text. It knows no idempotency key, so a request without an answer is never
    /// sent again by itself. `keepUnsent` gets the session and the message when the server made the
    /// session but did not send (the person has yet to allow the model's provider).
    static func start(
        _ request: Request,
        connection: ServerConnection,
        keepUnsent: (Session, String) -> Void
    ) async throws -> Session {
        guard let api = connection.apiClient else { throw StartError.offline }
        if connection.hasPlaces {
            let text = request.context.isEmpty
                ? request.text
                : request.text + "\n\n" + ReviewCommentsMarkdown.block(request.context)
            let created: APIClient.CreateSessionResponse
            do {
                created = try await api.createWorkspaceSession(
                    workspaceId: request.workspaceId,
                    name: request.name,
                    model: request.model,
                    prompt: text,
                    thinking: request.thinking.rawValue
                )
            } catch let refusal as AISharingRequiredError {
                // Not Now: the server made nothing, so there is nothing to look for.
                throw refusal
            } catch {
                throw StartError.unconfirmed(error.localizedDescription)
            }
            if created.prompted != true { keepUnsent(created.session, text) }
            return created.session
        }
        let created = try await api.createWorkspaceSession(
            workspaceId: request.workspaceId,
            name: request.name,
            model: request.model,
            thinking: request.thinking.rawValue,
            launchIdempotencyKey: request.key
        ).session
        let scope = SessionRouteScope.workspace(request.workspaceId)
        _ = try await api.resumeSession(scope: scope, sessionId: created.id)
        try await api.sendSessionCommand(
            scope: scope,
            sessionId: created.id,
            message: .prompt(
                message: request.text,
                context: request.context.isEmpty ? nil : request.context,
                requestId: request.key,
                clientTurnId: request.key
            )
        )
        return try await api.getSessionRecord(sessionId: created.id)
    }

    /// Where the session runs: `preferredId` (the entry's own workspace, or the one its
    /// composer names) when that is a host workspace, else the window's, else the last used
    /// one. A sandbox session reaches neither the host's files nor its `oppi` CLI.
    static func hostWorkspace(
        preferredId: String?,
        windowWorkspaceId: String?,
        in workspaces: [Workspace]
    ) -> Workspace? {
        let hosts = workspaces.filter { $0.runtime != .sandbox }
        for id in [preferredId, windowWorkspaceId].compactMap(\.self) {
            if let workspace = hosts.first(where: { $0.id == id }) { return workspace }
        }
        let lastUsed = AppPreferences.QuickSession.preferredWorkspaceId(in: hosts.map { (id: $0.id, name: $0.name) })
        return hosts.first { $0.id == lastUsed }
    }

    /// The host workspace when this app knows of none: one the server already has (this app
    /// may not have loaded it yet), else a plain workspace named Home, made once through the
    /// normal create path. It sends no folder, as Let Oppi Create a Folder does: the server
    /// refuses the home folder itself, which would claim every session under home. Home lists,
    /// renames, and deletes like any other, and later starts find it as a host workspace.
    static func homeWorkspace(connection: ServerConnection) async throws -> Workspace {
        guard let api = connection.apiClient else { throw StartError.offline }
        let workspace: Workspace
        if let existing = hostWorkspace(preferredId: nil, windowWorkspaceId: nil, in: try await api.listWorkspaces()) {
            workspace = existing
        } else {
            workspace = try await api.createWorkspace(CreateWorkspaceRequest(name: "Home"))
        }
        if let serverId = connection.currentServerId {
            connection.workspaceStore.upsert(workspace, serverId: serverId)
        }
        return workspace
    }

    /// The first message: what to create or change and how, then the person's request.
    /// `hasPlaces` is `ServerConnection.hasPlaces` of the server the session runs on.
    static func prompt(
        domain: ControlSessionDomain,
        intent: ControlSessionIntent,
        targetId: String?,
        targetName: String?,
        targetPath: String?,
        workspaceId: String?,
        workspaceName: String?,
        hasComments: Bool,
        hasPlaces: Bool,
        request: String
    ) -> String {
        let name = targetName.map { "“\($0)”" } ?? "it"
        let id = targetId ?? ""
        if hasPlaces {
            return placesPrompt(
                domain: domain, intent: intent, name: name, id: id, projectId: workspaceId, projectName: workspaceName,
                hasComments: hasComments, request: request
            )
        }
        var lines: [String] = switch (domain, intent) {
        case (.agents, .create):
            ["Create a saved Oppi Agent with the `oppi agent` CLI (`oppi agent create --help`)."]
        // Pi's page and its SYSTEM.md reader name no Agent, or Pi's own id.
        case (.agents, .revise) where id.isEmpty || id == "pi":
            ["Change Pi's global configuration in `~/.pi/agent`: `SYSTEM.md` replaces Pi's default "
                + "system prompt, `APPEND_SYSTEM.md` adds to it, and `settings.json` holds its defaults."]
        // One of Oppi's prompt texts, which is a file.
        case (.agents, .revise) where targetPath != nil:
            ["Change \(name): edit its file."]
        case (.agents, .revise):
            ["Change my saved Oppi Agent \(name) (`\(id)`) with the `oppi agent` CLI: "
                + "`oppi agent get \(id) --json` shows it, and `oppi agent update` changes it."]
        case (.schedules, .create):
            ["Create a recurring Oppi schedule with the `oppi schedule` CLI (`oppi schedule create --help`)."]
        case (.schedules, .revise):
            ["Change my Oppi schedule \(name) (`\(id)`) with the `oppi schedule` CLI: "
                + "`oppi schedule get \(id) --json` shows it, and `oppi schedule update` changes it."]
        case (.workspaces, .create):
            ["Create an Oppi workspace with the `oppi workspace` CLI (`oppi workspace create --help`). "
                + "Ask me about its folder and runtime (host or sandbox) when the request leaves them open."]
        case (.workspaces, .revise):
            ["Change my Oppi workspace \(name) (`\(id)`) with the `oppi workspace` CLI: "
                + "`oppi workspace get \(id) --json` shows it, and `oppi workspace update` changes it."]
        case (.themes, .create):
            ["Create a custom Oppi theme: one JSON file in the themes folder of Oppi's data directory "
                + "(`$OPPI_DATA_DIR/themes`, otherwise `~/.config/oppi/themes`). Oppi's themes.md describes it."]
        case (.themes, .revise):
            ["Change my Oppi theme \(name). Oppi's themes.md describes the format. Never edit a bundled or "
                + "Pi TUI theme: write a JSON file of the same name to the themes folder of Oppi's data directory instead."]
        case (.skills, _):
            ["Change my Skill \(name): edit its file, and any file a review comment names."]
        case (.extensions, _):
            ["Change my Pi extension \(name): edit its file, and files in its own folder that it imports. "
                + "Sessions load extensions when they start, so tell me to reload one to apply it."]
        }
        if let targetPath { lines.append("The file: `\(targetPath)`.") }
        if let workspaceId {
            let label = workspaceName.map { "“\($0)” (`\(workspaceId)`)" } ?? "`\(workspaceId)`"
            lines.append("It is for the workspace \(label).")
        }
        if hasComments { lines.append("Apply my review comments too.") }
        lines.append("Look at what is there before you change it, ask me when the request is unclear, "
            + "and tell me what you changed.")
        return text(lines, request: request)
    }

    /// The first message on a server that keeps its own places. Only schedules are offered there
    /// (`offers`); any other domain says nothing of how, which would be Oppi's way.
    private static func placesPrompt(
        domain: ControlSessionDomain,
        intent: ControlSessionIntent,
        name: String,
        id: String,
        projectId: String?,
        projectName: String?,
        hasComments: Bool,
        request: String
    ) -> String {
        guard domain == .schedules else { return text([], request: request) }
        let proposal = intent == .create
            ? "Propose a new schedule on this Pi"
            : "Propose a change to this Pi's schedule \(name) (`\(id)`)"
        var lines = [
            "\(proposal) with this Pi's own schedule tools: find them among your tools. "
                + "Never use the `oppi` command for it: that changes another server's schedules. "
                + "You can only propose it; I decide in the Inbox.",
        ]
        if let projectId {
            let label = projectName.map { "“\($0)” (`\(projectId)`)" } ?? "`\(projectId)`"
            lines.append("It is for the project \(label).")
        }
        if hasComments { lines.append("Apply my review comments too.") }
        lines.append("Look at what is there first, ask me when the request is unclear, and tell me what you proposed.")
        return text(lines, request: request)
    }

    private static func text(_ lines: [String], request: String) -> String {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let asked = request.isEmpty ? [] : (lines.isEmpty ? [] : [""]) + ["My request:", request]
        return (lines + asked).joined(separator: "\n")
    }

    enum StartError: LocalizedError {
        case offline
        /// A server that knows no idempotency key gave no session: why, in its words.
        case unconfirmed(String)

        var errorDescription: String? {
            switch self {
            case .offline: String(localized: "Server is offline.")
            case .unconfirmed(let reason):
                String(localized: "The session didn't start: \(reason) Look in your sessions before you send again, in case it did.")
            }
        }
    }
}
