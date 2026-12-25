import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "QuickSession")

struct AgentQuickSessionSubmitKey: Equatable {
    let serverId: String
    let workspaceId: String
    let worktreeId: String
    let agentId: String
    let prompt: String
    let attachmentIds: [String]
    let modelId: String?
    let thinkingLevel: ThinkingLevel?
    let engine: SessionEngine?
}

/// One Agent launch's stable launch and turn ids, kept across retries until
/// the server confirms delivery.
struct AgentQuickSessionSubmitAttempt {
    let key: AgentQuickSessionSubmitKey
    let launchIdempotencyKey: String
    let clientTurnId: String
    var sessionId: String?
    var uploadedAttachments: [ChatAttachmentRef]?
}

enum QuickSessionError: LocalizedError {
    case noConnection
    case noWorkspace
    case agentLaunchFailed(String)

    var errorDescription: String? {
        switch self {
        case .noConnection: return "Server is offline"
        case .noWorkspace: return "Choose a workspace first."
        case .agentLaunchFailed(let reason): return reason
        }
    }
}

/// Starting the session: plain Pi creates it (the chat sends the first
/// message), a saved Agent launches and is prompted here, then Quick Session
/// closes and opens the new chat.
extension QuickSessionModel {
    /// The model this launch names for AI sharing consent: the chosen one, else a saved
    /// Agent's own. Nil leaves the name to the server's catalog: its listed default
    /// (`isDefault`), or the one company every offered model belongs to.
    private var aiSharingModelId: String? {
        if let chosen = effectiveModelId { return chosen }
        guard selectedAgentId != nil else { return nil }
        return NewSessionModelOverride(explicitlySelectedModelId: selectedAgent?.sessionDefaults?.model).requestModelId
    }

    func handleSend(startsLiveVoice: Bool = false) {
        guard !isCreating else { return }
        guard isLoadingWorkspaceDefaults else { return launch(startsLiveVoice: startsLiveVoice) }
        // What the workspace sets is a moment away: wait for it, so the launch takes what the
        // composer then shows. Without it in time, the level shown goes and the server picks the
        // workspace's own model. Closing Quick Session ends the wait and sends nothing.
        isCreating = true
        launchWaitTask = Task { [weak self] in
            await self?.waitUntil(timeout: Self.workspaceDefaultsWait) { [weak self] in
                self?.isLoadingWorkspaceDefaults != true
            }
            guard let self else { return }
            isCreating = false
            guard !Task.isCancelled else { return }
            launch(startsLiveVoice: startsLiveVoice)
        }
    }

    private static let workspaceDefaultsWait: Duration = .seconds(2)

    /// The launch of `key` that waits for its answer, or a new one.
    private func agentAttempt(for key: AgentQuickSessionSubmitKey) -> AgentQuickSessionSubmitAttempt {
        if let agentSubmitAttempt, agentSubmitAttempt.key == key { return agentSubmitAttempt }
        let id = UUID().uuidString
        let attempt = AgentQuickSessionSubmitAttempt(
            key: key,
            launchIdempotencyKey: "ios-agent-launch-\(id)",
            clientTurnId: "quick-agent-\(id)"
        )
        agentSubmitAttempt = attempt
        return attempt
    }

    private func launch(startsLiveVoice: Bool) {
        guard !isCreating else { return }
        // A saved Agent may still be resolving; sending now would launch it as a plain session.
        if engineDecision.blocksLaunch {
            error = agentResolution == .failed
                ? "The saved Agent did not load. Choose Pi to start without it."
                : "Loading your Agent. Try again in a moment."
            return
        }
        // Files from a Shortcut or the draft, aimed at a server that takes no uploads.
        let usesProjectWord = selectedServerConnection()?.hasPlaces == true
        if !pendingAttachments.isEmpty, !acceptsAttachments {
            let noun = usesProjectWord ? "project" : "workspace"
            error = "This server can't receive attachments. Remove them, or choose a \(noun) on another server."
            return
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let transportText = PendingFileReference.appendReferenceBlock(
            to: trimmed,
            files: pendingRepoPointers
        )
        let launchDecision = QuickSessionLaunchRouting.plan(
            for: QuickSessionLaunchRequest(
                workspaceId: selectedWorkspace?.id,
                worktreeId: QuickSessionWorktreePickerPolicy.resolvedWorktreeId(
                    selectedId: selectedWorktreeId,
                    worktrees: worktrees
                ),
                agentId: selectedAgentId,
                prompt: transportText,
                hasAttachments: !pendingAttachments.isEmpty,
                hasRepoReferences: !pendingRepoPointers.isEmpty,
                startsLiveVoice: startsLiveVoice
            )
        )

        let plan: QuickSessionLaunchPlan
        switch launchDecision {
        case .success(let resolved):
            plan = resolved
        case .failure(let validationError):
            error = validationError == .missingWorkspace && usesProjectWord
                ? String(localized: "Choose a project first.")
                : validationError.localizedDescription
            return
        }

        guard let workspace = selectedWorkspace, workspace.id == plan.workspaceId else {
            error = usesProjectWord
                ? String(localized: "Choose a project first.")
                : QuickSessionLaunchValidationError.missingWorkspace.localizedDescription
            return
        }

        // Nothing is created or sent until this device allows the model provider (and, for a
        // call, the voice backend). Not Now keeps the sheet and its draft.
        let consentServerId = selectedServerId ?? windowServerId ?? "default"
        let consentConnection = selectedServerConnection() ?? coordinator.connectionOrStandIn(for: windowServerId)
        guard AISharingConsentPrompt.allowsModelSharing(
            modelId: aiSharingModelId,
            liveVoice: startsLiveVoice,
            serverId: consentServerId,
            connection: consentConnection
        ) else {
            Task { @MainActor [weak self] in
                guard let self, await AISharingConsentPrompt.requestModelSharing(
                    modelId: aiSharingModelId,
                    liveVoice: startsLiveVoice,
                    serverId: consentServerId,
                    connection: consentConnection,
                    from: presenter
                ) else { return }
                launch(startsLiveVoice: startsLiveVoice)
            }
            return
        }

        let modelId = effectiveModelId
        let thinking = thinkingLevel
        let agentThinking = agentThinkingOverride
        let submittedPayload = currentDraftPayload
        let submittedDraft = persistQuickSessionDraft()?.payload

        isCreating = true
        error = nil

        let telemetryStartedAtMs = ChatSessionTelemetry.nowMs()
        let hasMessage = !trimmed.isEmpty
        let hasAttachments = !pendingAttachments.isEmpty
        let hasRepoRefs = !pendingRepoPointers.isEmpty
        let hasAgent = selectedAgentId != nil
        let startsReadOnlyAgent = hasAgent && !consentConnection.changesAgents
        let isMainWorktree = plan.worktreeId == WorkspaceWorktree.mainId
        let workspaceSelection = selectedWorkspaceSelectionSource
        let launchedIncognito = launchesIncognito
        func recordCreate(workspaceId: String, failure: Error?) {
            Telemetry.record(
                AppQuickSessionCreate(
                    durationMs: Double(max(0, ChatSessionTelemetry.nowMs() - telemetryStartedAtMs)),
                    hasMessage: hasMessage,
                    hasModel: modelId != nil,
                    hasAttachments: hasAttachments,
                    hasRepoRefs: hasRepoRefs,
                    hasAgent: hasAgent,
                    incognito: launchedIncognito,
                    originSurface: .sheet,
                    workspaceSelection: workspaceSelection,
                    worktree: isMainWorktree ? .main : .other,
                    sessionEngine: TelemetryTag.SessionEngine(rawValue: engine.rawValue),
                    status: failure == nil ? .ok : .error,
                    errorKind: failure.map(TelemetryErrorKind.classify)
                ),
                workspaceId: workspaceId
            )
        }

        // Capture references before dismiss tears Quick Session down.
        let nav = navigation
        let coordinator = coordinator
        let serverId = selectedServerId ?? windowServerId ?? "default"
        let attachments = pendingAttachments
        let launchEngine = engineDecision.requestedEngine
        let incognito = launchesIncognito

        Task { @MainActor in
            // A locked server or workspace asks before anything is created or
            // sent; cancel keeps the sheet and its draft, and submits nothing.
            guard await ScopedLockService.shared.authorize(
                .workspace(serverId: serverId, workspaceId: workspace.id)
            ) else {
                isCreating = false
                restoreStoredDraftAfterLiveVoiceStart()
                return
            }
            do {
                // Use the correct server's API client
                guard let targetConnection = coordinator.connection(for: serverId),
                      let api = targetConnection.apiClient else {
                    throw QuickSessionError.noConnection
                }

                var session: Session
                let autoSendMessage: String?
                let autoSendAttachments: [PendingAttachment]?

                switch plan.mode {
                case .plainPi:
                    // Create session without prompt — we'll send through WebSocket
                    let response = try await api.createWorkspaceSession(
                        workspaceId: workspace.id,
                        model: modelId,
                        thinking: thinking.rawValue,
                        ephemeral: incognito ? true : nil,
                        worktreeId: plan.worktreeId,
                        engine: launchEngine
                    )
                    session = response.session
                    if incognito {
                        // The creator opens a new Incognito session without being asked.
                        ScopedLockService.shared.noteCreated(.session(session, serverId: serverId))
                    }
                    autoSendMessage = plan.shouldAutoSend ? transportText : nil
                    autoSendAttachments = plan.shouldAutoSend ? attachments : nil

                case .agent(let agentId):
                    // Keep stable launch and turn IDs until authoritative delivery is
                    // confirmed. Retrying an ambiguous HTTP failure must resume the same
                    // Agent session rather than create and prompt a second one.
                    let submitKey = AgentQuickSessionSubmitKey(
                        serverId: serverId,
                        workspaceId: workspace.id,
                        worktreeId: plan.worktreeId,
                        agentId: agentId,
                        prompt: plan.prompt,
                        attachmentIds: attachments.map(\.id),
                        modelId: modelId,
                        thinkingLevel: agentThinking,
                        engine: launchEngine
                    )
                    var attempt = agentAttempt(for: submitKey)

                    if startsReadOnlyAgent {
                        // The server makes the session with what the Agent is and may do. What was typed goes
                        // from the chat as it opens, as a plain session's does, and stays there if it is refused.
                        let response = try await api.startReadOnlyAgent(
                            agentId: agentId,
                            about: trimmed,
                            workspaceId: workspace.id,
                            model: modelId,
                            thinkingLevel: agentThinking,
                            request: attempt.launchIdempotencyKey
                        )
                        guard let started = response.session else { throw APIError.invalidResponse }
                        session = started
                        agentSubmitAttempt = nil
                        autoSendMessage = plan.prompt.isEmpty ? nil : plan.prompt
                        autoSendAttachments = attachments
                        break
                    }

                    let launchedSessionId: String
                    if let pendingSessionId = attempt.sessionId {
                        launchedSessionId = pendingSessionId
                    } else {
                        do {
                            let response = try await api.launchAgentSession(
                                agentId: agentId,
                                prompt: nil,
                                workspaceId: workspace.id,
                                worktreeId: plan.worktreeId,
                                model: modelId,
                                thinkingLevel: agentThinking,
                                engine: launchEngine,
                                idempotencyKey: attempt.launchIdempotencyKey
                            )
                            // Create-only launch: prompt is sent after attachment upload.
                            // Reject non-accepted receipts and missing sessions.
                            guard response.receipt.accepted, let launched = response.session else {
                                throw QuickSessionError.agentLaunchFailed(
                                    response.receipt.promptError
                                        ?? response.receipt.reason
                                        ?? "The Agent did not start. Review its configuration and try again."
                                )
                            }
                            launchedSessionId = launched.id
                            attempt.sessionId = launched.id
                            agentSubmitAttempt = attempt
                        } catch let failure as AgentLaunchFailureResponse {
                            launchFailure = failure
                            throw QuickSessionError.agentLaunchFailed(failure.localizedDescription)
                        }
                    }

                    let scope = SessionRouteScope.workspace(workspace.id)
                    session = try await api.resumeSession(scope: scope, sessionId: launchedSessionId)
                    let uploaded: [ChatAttachmentRef]
                    if let pendingUploads = attempt.uploadedAttachments {
                        uploaded = pendingUploads
                    } else {
                        uploaded = try await PendingAttachmentUploader.upload(
                            attachments,
                            api: api,
                            scope: scope,
                            sessionId: launchedSessionId
                        )
                        attempt.uploadedAttachments = uploaded
                        agentSubmitAttempt = attempt
                    }
                    // An Agent started into a Live Voice call may have nothing typed: the
                    // caller's first words are its first message.
                    if !plan.prompt.isEmpty || !uploaded.isEmpty {
                        try await api.sendSessionCommand(
                            scope: scope,
                            sessionId: launchedSessionId,
                            message: .prompt(
                                message: plan.prompt,
                                attachments: uploaded.isEmpty ? nil : uploaded,
                                requestId: attempt.clientTurnId,
                                clientTurnId: attempt.clientTurnId
                            )
                        )
                    }
                    session = try await api.getSessionRecord(sessionId: launchedSessionId)
                    agentSubmitAttempt = nil
                    autoSendMessage = nil
                    autoSendAttachments = nil
                }

                // Upsert into the target server's session store — not the
                // active server's store, which may differ for cross-server
                // quick sessions.
                targetConnection.sessionStore.upsert(session)

                AppPreferences.QuickSession.saveWorkspaceId(workspace.id)
                if shouldRememberAgentSelection {
                    AppPreferences.QuickSession.saveAgentId(selectedAgentId)
                }
                recordCreate(workspaceId: workspace.id, failure: nil)
                logger.notice("Quick session created: \(session.id, privacy: .public) in workspace \(workspace.name, privacy: .public)")

                // Single atomic write — QuickSessionPresentation unpacks it on dismiss.
                nav.pendingQuickSessionNav = QuickSessionNav(
                    target: WorkspaceNavTarget(serverId: serverId, workspace: workspace),
                    sessionId: session.id,
                    autoSendMessage: autoSendMessage,
                    autoSendAttachments: autoSendAttachments,
                    startsLiveVoice: startsLiveVoice
                )

                launchedDraftPayload = submittedPayload
                if let submittedDraft {
                    composerDraftStore?.clearQuickSessionDraft(ifPayload: submittedDraft)
                }
                onDismiss()
            } catch {
                if let failure = error as? AgentLaunchFailureResponse {
                    launchFailure = failure
                }
                recordCreate(workspaceId: workspace.id, failure: error)
                self.error = error.localizedDescription
                offersTryAgain = startsReadOnlyAgent
                isCreating = false
                logger.error("Quick session creation failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
