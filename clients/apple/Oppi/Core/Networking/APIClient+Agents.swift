import Foundation

// MARK: - Agents & Schedules

extension APIClient {
    func uploadIconAsset(data body: Data, contentType: String) async throws -> IconAssetRecord {
        let (data, response) = try await request(
            "POST",
            path: "/icon-assets",
            body: body,
            contentType: contentType
        )
        try checkStatus(response, data: data)
        return try JSONDecoder().decode(IconAssetUploadResponse.self, from: data).asset
    }

    func fetchIconAsset(assetId: String) async throws -> Data {
        let encodedAssetId = try percentEncodePathSegment(assetId)
        return try await get("/icon-assets/\(encodedAssetId)")
    }

    // listAgents, updateAgentNative (the one rename), and archiveAgent report
    // what they return to `AgentShortcutPhrases`, which keeps Siri's Agent names current.

    func listAgents(includeArchived: Bool = false) async throws -> [AgentDefinitionSummary] {
        try await agentList(includeArchived: includeArchived).agents
    }

    func agentList(includeArchived: Bool = false) async throws -> AgentListResponse {
        // A server with `capabilities.readOnlyAgents` tells of its agents only an app that says it knows them.
        let suffix = includeArchived ? "&includeArchived=true" : ""
        let list = try await get("/agents?draws=readOnlyAgents\(suffix)", as: AgentListResponse.self)
        AgentShortcutPhrases.shared.saw(list.agents.map(AgentShortcutPhrases.Sighting.init))
        return list
    }

    func getAgent(_ agentId: String) async throws -> StoredAgentDefinition {
        let encodedAgentId = try percentEncodePathSegment(agentId)
        return try await get("/agents/\(encodedAgentId)", as: AgentResponse.self).agent
    }

    /// CAS patch so a model-star tap cannot overwrite a concurrent Agent edit.
    func setAgentDefaultModel(
        agentId: String,
        version: Int,
        model: String
    ) async throws -> StoredAgentDefinition {
        struct Defaults: Encodable { let model: String }
        struct Patch: Encodable { let sessionDefaults: Defaults }
        let encodedId = try percentEncodePathSegment(agentId)
        return try await patch(
            "/agents/\(encodedId)?expectedVersion=\(version)",
            body: Patch(sessionDefaults: Defaults(model: model)),
            as: AgentResponse.self
        ).agent
    }

    /// CAS patch of an Agent's prompt alone, as the in-app editor writes it: the
    /// text and its append/replace mode, nothing else. An empty text clears the
    /// custom prompt instead of failing validation (the server refuses an empty one).
    func updateAgentInstructions(
        agentId: String,
        expectedVersion: Int,
        mode: AgentInstructionMode,
        text: String
    ) async throws -> StoredAgentDefinition {
        struct Instructions: Encodable {
            let mode: AgentInstructionMode
            let text: String
        }
        struct Patch: Encodable {
            let instructions: Instructions?

            private enum CodingKeys: String, CodingKey { case instructions }

            // An empty prompt must reach the server as an explicit null (which
            // clears the custom prompt), not as an omitted field.
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                if let instructions {
                    try c.encode(instructions, forKey: .instructions)
                } else {
                    try c.encodeNil(forKey: .instructions)
                }
            }
        }
        let encodedId = try percentEncodePathSegment(agentId)
        let patchBody = Patch(
            instructions: text.isEmpty ? nil : Instructions(mode: mode, text: text)
        )
        return try await patch(
            "/agents/\(encodedId)?expectedVersion=\(expectedVersion)",
            body: patchBody,
            as: AgentResponse.self
        ).agent
    }

    /// CAS patch of a Schedule's prompt alone. The prompt is required, so the
    /// server refuses an empty one.
    func updateAgentSchedulePrompt(
        scheduleId: String,
        expectedVersion: Int,
        prompt: String
    ) async throws -> AgentScheduleSummary {
        struct Action: Encodable { let prompt: String }
        struct Patch: Encodable { let action: Action }
        let encodedId = try percentEncodePathSegment(scheduleId)
        return try await patch(
            "/schedules/\(encodedId)?expectedVersion=\(expectedVersion)",
            body: Patch(action: Action(prompt: prompt)),
            as: AgentScheduleSummaryResponse.self
        ).schedule
    }

    func updateAgentNative(
        agentId: String,
        name: String,
        description: String?,
        instructions: AgentInstructions?,
        capabilities: AgentCapabilities?,
        context: AgentContext?,
        model: String?,
        thinkingLevel: ThinkingLevel?,
        fallbackModels: [String]? = nil,
        chatStyle: AgentChatStyle? = nil,
        previouslyHadChatStyle: Bool = false,
        launchConstraints: AgentLaunchConstraints? = nil,
        previouslyHadLaunchConstraints: Bool = false,
        expectedVersion: Int? = nil
    ) async throws -> StoredAgentDefinition {
        let encodedAgentId = try percentEncodePathSegment(agentId)
        let query = expectedVersion.map { "?expectedVersion=\($0)" } ?? ""
        let agent = try await patch(
            "/agents/\(encodedAgentId)\(query)",
            body: NativeAgentUpdateBody(
                name: name,
                description: description,
                instructions: instructions,
                capabilities: capabilities,
                context: context,
                sessionDefaults: .init(
                    model: model,
                    thinkingLevel: thinkingLevel,
                    fallbackModels: fallbackModels
                ),
                chatStyle: chatStyle,
                includesChatStyle: chatStyle != nil || previouslyHadChatStyle,
                launchConstraints: launchConstraints,
                includesLaunchConstraints: launchConstraints != nil
                    || previouslyHadLaunchConstraints
            ),
            as: AgentResponse.self
        ).agent
        AgentShortcutPhrases.shared.saw([.init(agent)])
        return agent
    }

    /// One Agent's chat style, or none for the app's own Style setting, leaving
    /// the rest of its definition alone.
    func setAgentChatStyle(
        agentId: String,
        chatStyle: AgentChatStyle?,
        expectedVersion: Int? = nil
    ) async throws -> StoredAgentDefinition {
        struct Patch: Encodable {
            let chatStyle: AgentChatStyle?

            private enum CodingKeys: String, CodingKey { case chatStyle }

            // None must reach the server as an explicit null (which clears the
            // Agent's own style), not as an omitted field.
            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeNullable(chatStyle, forKey: .chatStyle)
            }
        }
        let encodedAgentId = try percentEncodePathSegment(agentId)
        let query = expectedVersion.map { "?expectedVersion=\($0)" } ?? ""
        return try await patch(
            "/agents/\(encodedAgentId)\(query)",
            body: Patch(chatStyle: chatStyle),
            as: AgentResponse.self
        ).agent
    }

    func updateAgentIcon(agentId: String, icon: IconChoice) async throws -> StoredAgentDefinition {
        struct IconUpdateBody: Encodable {
            let icon: IconChoice
        }

        let encodedAgentId = try percentEncodePathSegment(agentId)
        return try await patch("/agents/\(encodedAgentId)", body: IconUpdateBody(icon: icon), as: AgentResponse.self).agent
    }

    // MARK: With `capabilities.agentEditor`

    func agentEditorOptions() async throws -> AgentEditorOptions {
        try await get("/agents/options", as: AgentEditorOptions.self)
    }

    /// Makes an Agent of `fields`; the same `key` is one Agent, and what is sent last counts. `anyway`: also over somebody
    /// else's change since.
    func makeAgent(_ fields: [String: JSONValue], key: String, anyway: Bool) async throws -> StoredAgentDefinition {
        let body = fields.merging(["idempotencyKey": .string(key)]) { _, key in key }
        let agent = try await post("/agents\(anyway ? "?anyway=true" : "")", body: body, as: AgentResponse.self).agent
        AgentShortcutPhrases.shared.saw([.init(agent)])
        return agent
    }

    /// Changes only `fields`. Without `expectedVersion` they are written over whatever it is by now.
    func changeAgent(_ agentId: String, _ fields: [String: JSONValue], expectedVersion: Int?) async throws -> StoredAgentDefinition {
        let query = expectedVersion.map { "?expectedVersion=\($0)" } ?? ""
        let agent = try await patch(
            "/agents/\(try percentEncodePathSegment(agentId))\(query)", body: fields, as: AgentResponse.self
        ).agent
        AgentShortcutPhrases.shared.saw([.init(agent)])
        return agent
    }

    /// Sets an Agent's picture and returns the asset it became.
    func setAgentPicture(_ agentId: String, _ picture: Data) async throws -> String {
        struct Response: Decodable { let icon: IconChoice }
        let (data, response) = try await request(
            "PUT", path: "/agents/\(try percentEncodePathSegment(agentId))/icon", body: picture, contentType: IconImageImport.uploadContentType
        )
        try checkStatus(response, data: data)
        guard let assetId = try JSONDecoder().decode(Response.self, from: data).icon.assetId else { throw APIError.invalidResponse }
        return assetId
    }

    func removeAgentPicture(_ agentId: String) async throws {
        _ = try await delete("/agents/\(try percentEncodePathSegment(agentId))/icon")
    }

    func archiveAgent(agentId: String) async throws -> StoredAgentDefinition {
        let encodedAgentId = try percentEncodePathSegment(agentId)
        let agent = try await delete("/agents/\(encodedAgentId)", as: AgentResponse.self).agent
        AgentShortcutPhrases.shared.saw([.init(agent)])
        return agent
    }

    func launchAgentSession(
        agentId: String,
        prompt: String?,
        workspaceId: String,
        worktreeId: String? = nil,
        model: String? = nil,
        thinkingLevel: ThinkingLevel? = nil,
        sessionName: String? = nil,
        engine: SessionEngine? = nil,
        idempotencyKey: String = "ios-agent-launch-\(UUID().uuidString)"
    ) async throws -> AgentSessionLaunchResponse {
        struct PromptBody: Encodable {
            let text: String
        }
        struct TargetBody: Encodable {
            let workspaceId: String
            let worktreeId: String?
        }
        struct OverridesBody: Encodable {
            let model: String?
            let thinkingLevel: ThinkingLevel?
        }
        struct Body: Encodable {
            let prompt: PromptBody?
            let target: TargetBody
            let overrides: OverridesBody?
            let sessionName: String?
            let engine: SessionEngine?
            let idempotencyKey: String
        }

        let encodedAgentId = try percentEncodePathSegment(agentId)
        let cleanModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let overrides = (cleanModel?.isEmpty == false || thinkingLevel != nil)
            ? OverridesBody(model: cleanModel?.isEmpty == false ? cleanModel : nil, thinkingLevel: thinkingLevel)
            : nil
        let body = Body(
            prompt: prompt?.nilIfBlank.map { PromptBody(text: $0) },
            target: TargetBody(workspaceId: workspaceId, worktreeId: worktreeId?.nilIfBlank),
            overrides: overrides,
            sessionName: sessionName?.nilIfBlank,
            engine: engine,
            idempotencyKey: idempotencyKey
        )
        let (data, response) = try await request(
            "POST",
            path: "/agents/\(encodedAgentId)/sessions",
            body: body
        )
        if let http = response as? HTTPURLResponse,
           http.statusCode == 422,
           let failure = try? JSONDecoder().decode(AgentLaunchFailureResponse.self, from: data) {
            throw failure
        }
        try checkStatus(response, data: data)
        return try JSONDecoder().decode(AgentSessionLaunchResponse.self, from: data)
    }

    /// Starts an Agent on a server with `capabilities.readOnlyAgents`. The session comes without a message: the
    /// chat sends the first one. Asked again with one `request`, the same session comes back. `about` is what the
    /// person wrote, which names the session.
    func startReadOnlyAgent(
        agentId: String,
        about: String,
        workspaceId: String,
        model: String?,
        thinkingLevel: ThinkingLevel?,
        request key: String
    ) async throws -> AgentSessionLaunchResponse {
        struct Target: Encodable { let workspaceId: String }
        struct Overrides: Encodable {
            let model: String?
            let thinkingLevel: ThinkingLevel?
        }
        struct Body: Encodable {
            let target: Target
            let overrides: Overrides
            let about: String
            let idempotencyKey: String
            let sharing: AISharing
        }
        let encodedAgentId = try percentEncodePathSegment(agentId)
        return try await AISharingGate.sending(with: aiSharing) {
            try await post(
                "/agents/\(encodedAgentId)/sessions",
                body: Body(
                    target: Target(workspaceId: workspaceId),
                    overrides: Overrides(model: model, thinkingLevel: thinkingLevel),
                    about: String(about.prefix(1_000)),
                    idempotencyKey: key,
                    sharing: sharingToSend()
                ),
                as: AgentSessionLaunchResponse.self
            )
        }
    }

    func listAgentSchedules(status: AgentScheduleStatus? = nil) async throws -> [AgentScheduleSummary] {
        let suffix = status.map { "?status=\($0.rawValue)" } ?? ""
        return try await get("/schedules\(suffix)", as: AgentScheduleListResponse.self).schedules
    }

    /// Past runs with their sessions' outcomes and upcoming occurrences in `[from, to)`, at most
    /// 62 days.
    func scheduleCalendar(from: Date, to: Date) async throws -> ScheduleCalendarResponse {
        let fromMs = Int64((from.timeIntervalSince1970 * 1000).rounded(.down))
        let toMs = Int64((to.timeIntervalSince1970 * 1000).rounded(.down))
        return try await get("/schedules/calendar?from=\(fromMs)&to=\(toMs)", as: ScheduleCalendarResponse.self)
    }

    func getAgentSchedule(_ scheduleId: String) async throws -> AgentSchedule {
        let encodedScheduleId = try percentEncodePathSegment(scheduleId)
        return try await get("/schedules/\(encodedScheduleId)", as: AgentScheduleResponse.self).schedule
    }

    func createAgentSchedule(
        name: String,
        trigger: AgentScheduleTrigger,
        action: AgentScheduleAction
    ) async throws -> AgentScheduleSummary {
        struct Body: Encodable {
            let name: String
            let trigger: AgentScheduleTrigger
            let action: AgentScheduleAction
        }
        return try await post(
            "/schedules",
            body: Body(name: name, trigger: trigger, action: action),
            as: AgentScheduleSummaryResponse.self
        ).schedule
    }

    func updateAgentScheduleNative(
        scheduleId: String,
        name: String,
        trigger: AgentScheduleTrigger,
        action: AgentScheduleAction,
        expectedVersion: Int? = nil
    ) async throws -> AgentScheduleSummary {
        let encodedScheduleId = try percentEncodePathSegment(scheduleId)
        let query = expectedVersion.map { "?expectedVersion=\($0)" } ?? ""
        return try await patch(
            "/schedules/\(encodedScheduleId)\(query)",
            body: NativeScheduleUpdateBody(
                name: name,
                trigger: trigger,
                action: NativeScheduleActionUpdate(action)
            ),
            as: AgentScheduleSummaryResponse.self
        ).schedule
    }

    func pauseAgentSchedule(_ scheduleId: String) async throws -> AgentScheduleSummary {
        try await scheduleStateMutation(scheduleId: scheduleId, action: "pause")
    }

    func resumeAgentSchedule(_ scheduleId: String) async throws -> AgentScheduleSummary {
        try await scheduleStateMutation(scheduleId: scheduleId, action: "resume")
    }

    func archiveAgentSchedule(_ scheduleId: String) async throws -> AgentScheduleSummary {
        try await scheduleStateMutation(scheduleId: scheduleId, action: "archive")
    }

    func restoreAgentSchedule(_ scheduleId: String) async throws -> AgentScheduleSummary {
        try await scheduleStateMutation(scheduleId: scheduleId, action: "restore")
    }

    func runAgentSchedule(_ scheduleId: String) async throws -> AgentScheduleRunSummary {
        struct Body: Encodable {
            let requestId: String
            let sharing: AISharing
        }
        let encodedScheduleId = try percentEncodePathSegment(scheduleId)
        let requestId = "ios-manual-\(UUID().uuidString)"
        return try await AISharingGate.sending(with: aiSharing) {
            try await post(
                "/schedules/\(encodedScheduleId)/run",
                body: Body(requestId: requestId, sharing: sharingToSend()),
                as: AgentScheduleRunResponse.self
            ).run
        }
    }

    /// Brings back the put-away session of a run that has an `archivedSessionId`; the answer has its
    /// `sessionId`, which opens at once. Asked again, it answers the same.
    func openAgentScheduleRun(scheduleId: String, runId: String) async throws -> AgentScheduleRunSummary {
        let encodedScheduleId = try percentEncodePathSegment(scheduleId)
        let encodedRunId = try percentEncodePathSegment(runId)
        return try await post(
            "/schedules/\(encodedScheduleId)/runs/\(encodedRunId)/open",
            body: EmptyBody(),
            as: AgentScheduleRunResponse.self
        ).run
    }

    func listAgentScheduleRuns(scheduleId: String, limit: Int = 20) async throws -> [AgentScheduleRunSummary] {
        let encodedScheduleId = try percentEncodePathSegment(scheduleId)
        let runs = try await get(
            "/schedules/\(encodedScheduleId)/runs?limit=\(limit)&order=desc",
            as: AgentScheduleRunsResponse.self
        ).runs
        return runs.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id > $1.id
        }
    }

    private func scheduleStateMutation(scheduleId: String, action: String) async throws -> AgentScheduleSummary {
        let encodedScheduleId = try percentEncodePathSegment(scheduleId)
        return try await post(
            "/schedules/\(encodedScheduleId)/\(action)",
            body: EmptyBody(),
            as: AgentScheduleSummaryResponse.self
        ).schedule
    }
}

private struct NativeAgentUpdateBody: Encodable {
    /// Capabilities go key by key: omitted means the server's default, so going back
    /// to every plugin or every MCP server sends an explicit null to clear the list.
    struct Capabilities: Encodable {
        let capabilities: AgentCapabilities

        enum CodingKeys: String, CodingKey {
            case tools, ask, notify, subagent, plugins, mcp
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeNullable(capabilities.tools, forKey: .tools)
            try container.encodeNullable(capabilities.ask, forKey: .ask)
            try container.encodeNullable(capabilities.notify, forKey: .notify)
            try container.encodeNullable(capabilities.subagent, forKey: .subagent)
            try container.encodeNullable(capabilities.plugins, forKey: .plugins)
            try container.encodeNullable(capabilities.mcp, forKey: .mcp)
        }
    }

    struct Context: Encodable {
        let context: AgentContext

        enum CodingKeys: String, CodingKey {
            case skills, contextFiles, sessionHistory
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeNullable(context.skills, forKey: .skills)
            try container.encodeNullable(context.contextFiles, forKey: .contextFiles)
            try container.encodeNullable(context.sessionHistory, forKey: .sessionHistory)
        }
    }

    struct SessionDefaults: Encodable {
        let model: String?
        let thinkingLevel: ThinkingLevel?
        /// Sent only by an editor that shows the list (`agentCapabilities` v3); the
        /// server merges defaults key by key, so leaving it out keeps the stored list,
        /// and an empty list clears it.
        var fallbackModels: [String]? = nil

        enum CodingKeys: String, CodingKey {
            case model, thinkingLevel, fallbackModels
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeNullable(model, forKey: .model)
            try container.encodeNullable(thinkingLevel, forKey: .thinkingLevel)
            try container.encodeIfPresent(fallbackModels, forKey: .fallbackModels)
        }
    }

    let name: String
    let description: String?
    let instructions: AgentInstructions?
    let capabilities: AgentCapabilities?
    let context: AgentContext?
    let sessionDefaults: SessionDefaults
    let chatStyle: AgentChatStyle?
    let includesChatStyle: Bool
    let launchConstraints: AgentLaunchConstraints?
    let includesLaunchConstraints: Bool

    /// The server merges launch constraints key by key, so a cleared constraint is sent as
    /// null; an omitted key would keep its stored value.
    struct LaunchConstraints: Encodable {
        let constraints: AgentLaunchConstraints

        enum CodingKeys: String, CodingKey {
            case allowedWorkspaceIds, requiredRuntime, requiredEngine
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeNullable(constraints.allowedWorkspaceIds, forKey: .allowedWorkspaceIds)
            try container.encodeNullable(constraints.requiredRuntime, forKey: .requiredRuntime)
            try container.encodeNullable(constraints.requiredEngine, forKey: .requiredEngine)
        }
    }

    enum CodingKeys: String, CodingKey {
        case name, description, instructions, capabilities, context, sessionDefaults, chatStyle, launchConstraints
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeNullable(description, forKey: .description)
        try container.encodeNullable(instructions, forKey: .instructions)
        try container.encodeNullable(capabilities.map(Capabilities.init), forKey: .capabilities)
        try container.encodeNullable(context.map(Context.init), forKey: .context)
        try container.encode(sessionDefaults, forKey: .sessionDefaults)
        // Sent only when the Agent has or gets a style, so a server that predates
        // the field still takes every other edit; null goes back to following the
        // app setting.
        if includesChatStyle {
            try container.encodeNullable(chatStyle, forKey: .chatStyle)
        }
        if includesLaunchConstraints {
            try container.encodeNullable(launchConstraints.map(LaunchConstraints.init), forKey: .launchConstraints)
        }
    }
}

private struct NativeScheduleUpdateBody: Encodable {
    let name: String
    let trigger: AgentScheduleTrigger
    let action: NativeScheduleActionUpdate
}

private struct NativeScheduleActionUpdate: Encodable {
    let action: AgentScheduleAction

    init(_ action: AgentScheduleAction) {
        self.action = action
    }

    private enum CodingKeys: String, CodingKey {
        case workspaceId, sessionId, prompt, agentId, model, thinkingLevel, name, streamingBehavior
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch action {
        case .newSession(
            let workspaceId,
            let prompt,
            let agentId,
            let model,
            let thinkingLevel,
            _,
            let name
        ):
            try container.encode(workspaceId, forKey: .workspaceId)
            try container.encode(prompt, forKey: .prompt)
            try container.encodeNullable(agentId, forKey: .agentId)
            try container.encodeNullable(model, forKey: .model)
            try container.encodeNullable(thinkingLevel, forKey: .thinkingLevel)
            try container.encodeNullable(name, forKey: .name)
        case .existingSession(let workspaceId, let sessionId, let prompt, let streamingBehavior):
            try container.encode(workspaceId, forKey: .workspaceId)
            try container.encode(sessionId, forKey: .sessionId)
            try container.encode(prompt, forKey: .prompt)
            try container.encodeNullable(streamingBehavior, forKey: .streamingBehavior)
        }
    }
}

private extension KeyedEncodingContainer {
    mutating func encodeNullable<T: Encodable>(_ value: T?, forKey key: Key) throws {
        if let value {
            try encode(value, forKey: key)
        } else {
            try encodeNil(forKey: key)
        }
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
