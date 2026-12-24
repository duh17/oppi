import AppIntents
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "AskOppiIntent")

/// App Intent that sends a prompt to the server without opening the app.
struct AskOppiIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Pi"
    // periphery:ignore
    static let description: IntentDescription = "Send a message to start a new agent session without opening the app." // periphery:ignore

    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }
    /// Runs without opening Oppi, unless App Lock needs Oppi forward to unlock.
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
#if compiler(>=6.4)
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }
#endif

    @Parameter(title: "Message", inputConnectionBehavior: .connectToPreviousIntentResult)
    var message: String

    @Parameter(title: "Workspace")
    var workspace: WorkspaceEntity?

    @Parameter(title: "Model")
    var model: String?

    @Parameter(title: "Thinking Level")
    var thinking: ThinkingLevelEnum?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // A locked Oppi comes forward and unlocks before anything connects.
        guard await AppLockIntentGate.unlockIfNeeded(
            continueInForeground: { try await continueInForeground(alwaysConfirm: false) }
        ) else {
            return .result(dialog: IntentDialog(stringLiteral: AppLockIntentGate.refusalDialog()))
        }

        let servers: [PairedServer]
        do {
            servers = try IntentPairedServers.load()
        } catch {
            return .result(dialog: IntentDialog(stringLiteral: IntentPairedServers.dialog(for: error)))
        }
        guard let server = pairedServer(in: servers) else {
            return .result(dialog: "No paired server found. Open Oppi to pair first.")
        }

        do {
            let message = try await ServerTransportAPIClient.withClient(for: server, pairedServers: servers) { api in
                await performRequest(api: api, serverId: server.id) { sessionId, workspaceId in
                    await AppDelegate.opener?.keepUnsentPrompt(
                        message, serverId: server.id, sessionId: sessionId, workspaceId: workspaceId
                    ) ?? false
                }
            }
            return .result(dialog: IntentDialog(stringLiteral: message))
        } catch {
            logger.error("Failed to prepare intent transport: \(error)")
            return .result(dialog: "Could not connect to server.")
        }
    }

    /// `keepUnsent` saves a message the server did not send as the new session's draft.
    @MainActor
    func performRequest(
        api: APIClient,
        serverId: String,
        keepUnsent: @MainActor (_ sessionId: String, _ workspaceId: String) async -> Bool
    ) async -> String {
        let targetWorkspaceId: String
        let workspaceSelectionSource: String
        if let workspace {
            targetWorkspaceId = workspace.workspaceId
            workspaceSelectionSource = "explicit"
        } else {
            do {
                let workspaces = try await api.listWorkspaces()
                guard !workspaces.isEmpty else {
                    return "No workspaces configured on the server."
                }

                if let preferred = AppPreferences.QuickSession.preferredWorkspaceSelection(
                    in: workspaces.map { (id: $0.id, name: $0.name) }
                ) {
                    targetWorkspaceId = preferred.id
                    workspaceSelectionSource = preferred.source
                } else {
                    targetWorkspaceId = workspaces[0].id
                    workspaceSelectionSource = "first_available"
                }
            } catch {
                logger.error("Failed to list workspaces: \(error)")
                return "Could not connect to server."
            }
        }

        // A locked server or workspace asks before anything is created.
        guard await AppLockIntentGate.authorizeScope(
            .workspace(serverId: serverId, workspaceId: targetWorkspaceId),
            continueInForeground: { try await continueInForeground(alwaysConfirm: false) }
        ) else {
            return AppLockIntentGate.scopeLockedDialog()
        }

        if let refusal = await IntentAISharingGate.refusal(api: api, serverId: serverId, modelId: model) {
            return refusal
        }

        let telemetryStartedAtMs = ChatSessionTelemetry.nowMs()
        let hasMessage = !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        func recordCreate(status: AppQuickSessionCreate.Status, errorKind: TelemetryTag.ErrorKind?) {
            Telemetry.record(
                AppQuickSessionCreate(
                    durationMs: Double(max(0, ChatSessionTelemetry.nowMs() - telemetryStartedAtMs)),
                    hasMessage: hasMessage,
                    hasModel: model != nil,
                    originSurface: .intent,
                    workspaceSelection: workspaceSelectionSource,
                    status: status,
                    errorKind: errorKind
                ),
                workspaceId: targetWorkspaceId
            )
        }

        do {
            let response = try await api.createWorkspaceSession(
                workspaceId: targetWorkspaceId,
                model: model,
                prompt: message,
                thinking: thinking?.rawValue
            )
            let prompted = response.prompted ?? false
            let sessionName = response.session.name ?? response.session.id
            // An intent whose prompt was not delivered created a session nobody is working in.
            recordCreate(
                status: prompted ? .ok : .error,
                errorKind: prompted ? nil : .promptDelivery
            )
            if prompted {
                logger.error("Quick dispatch succeeded: session=\(response.session.id)")
                return "Session started: \(sessionName)"
            }

            logger.warning("Session created but prompt delivery failed: \(response.session.id)")
            guard hasMessage else { return "Session created but agent failed to start. Open Oppi to retry." }
            return await keepUnsent(response.session.id, targetWorkspaceId)
                ? "Nothing was sent. Your message is the draft of a new chat. Open it in Oppi to send it."
                : "Nothing was sent, and your message could not be kept. Open Oppi and write it in the new chat."
        } catch {
            recordCreate(status: .error, errorKind: TelemetryErrorKind.classify(error))
            if let refusal = IntentAISharingGate.refusal(of: error) { return refusal }
            logger.error("Quick dispatch failed: \(error)")
            return "Failed to create session: \(error.localizedDescription)"
        }
    }

    /// The workspace's server when one is selected; otherwise the first paired server.
    private func pairedServer(in servers: [PairedServer]) -> PairedServer? {
        if let workspace {
            return servers.first(where: { $0.id == workspace.serverId })
        }
        return servers.first
    }
}
