import Foundation

struct SharedSessionLink: Sendable, Equatable {
    let shareURL: String
    let gistURL: String
    let gistID: String
}

struct ShareSessionRedactionFinding: Sendable, Equatable {
    let kind: String
    let count: Int
    let replacement: String
    let samples: [String]
}

struct ShareSessionRedactionReport: Sendable, Equatable {
    let policy: ShareSessionRedactionPolicy?
    let totalReplacements: Int
    let findings: [ShareSessionRedactionFinding]
}

struct SharedSessionPublishResult: Sendable, Equatable {
    let link: SharedSessionLink
    let redaction: ShareSessionRedactionReport?
}

struct ShareSessionScanFinding: Sendable, Equatable {
    let kind: String
    let count: Int
}

struct ShareSessionPrepareResult: Sendable, Equatable {
    let canPublish: Bool
    let blocked: Bool
    let findings: [ShareSessionScanFinding]
    let artifactBytes: Int?
    let redaction: ShareSessionRedactionReport?
}

enum ShareSessionRequestError: LocalizedError {
    case timedOut
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .timedOut:
            return "Share request timed out. Please try again."
        case .failed(let message):
            return message
        }
    }
}

// MARK: - Model, Thinking, and Slash Commands

extension ServerConnection {
    // ── Model ──

    /// Switches `sessionId`, the chat the person picked in. Its stream carries the switch while
    /// that chat is focused; once another one is, also while the AI sharing question was up, the
    /// session-addressed HTTP command does.
    func setModel(provider: String, modelId: String, sessionId: String, persist: Bool = false) async throws {
        let bootstrapTimeout = _sessionBootstrapWaitTimeoutForTesting ?? .seconds(3)
        if isFocusedSession(sessionId),
           await waitForFocusedSessionBootstrap(sessionId: sessionId, timeout: bootstrapTimeout) {
            do {
                _ = try await sender.sendCommandAwaitingResult(
                    command: "set_model", timeout: MessageSender.commandRequestTimeoutDefault, sessionIdOverride: sessionId
                ) { requestId in
                    .setModel(
                        provider: provider,
                        modelId: modelId,
                        requestId: requestId,
                        persist: persist ? true : nil
                    )
                }
                return
            } catch {
                // Not Now stands wherever the person is.
                if isFocusedSession(sessionId) || error is AISharingRequiredError { throw error }
            }
        }

        // A session whose runtime cannot start (e.g. its model lost provider auth)
        // never sends its `connected` bootstrap, so a stream command would be dropped.
        // Over HTTP the server retargets the stored model for the next open, or returns
        // the live runtime's result if the session started meanwhile.
        guard let routeScope = sessionStore.routeScope(for: sessionId), let apiClient else {
            throw WebSocketError.notConnected
        }
        try await apiClient.sendSessionCommand(
            scope: routeScope,
            sessionId: sessionId,
            message: .setModel(
                provider: provider,
                modelId: modelId,
                requestId: UUID().uuidString,
                persist: persist ? true : nil
            )
        )
    }

    /// Runs a card's action on the focused session (`run_card_action`): for a
    /// `pickModel` action, `model` is the picked `provider/id`. A session that just
    /// resumed may not have its stream yet, so the command then goes over HTTP.
    func runCardAction(entry: Int, action: String, model: String) async throws {
        guard let sessionId = focusedSessionId else { throw WebSocketError.notConnected }
        let bootstrapTimeout = _sessionBootstrapWaitTimeoutForTesting ?? .seconds(3)
        if await waitForFocusedSessionBootstrap(sessionId: sessionId, timeout: bootstrapTimeout) {
            _ = try await sendCommandAwaitingResult(command: "run_card_action") { requestId in
                .runCardAction(entry: entry, action: action, model: model, requestId: requestId)
            }
            return
        }
        guard let routeScope = sessionStore.routeScope(for: sessionId), let apiClient else {
            throw WebSocketError.notConnected
        }
        try await apiClient.sendSessionCommand(
            scope: routeScope,
            sessionId: sessionId,
            message: .runCardAction(entry: entry, action: action, model: model, requestId: UUID().uuidString)
        )
    }

    private func waitForFocusedSessionBootstrap(sessionId: String, timeout: Duration) async -> Bool {
        let startedAt = ContinuousClock.now
        while !sessionStreamCoordinator.hasSessionBootstrap(sessionId: sessionId) {
            if Task.isCancelled || ContinuousClock.now - startedAt >= timeout {
                return false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    // ── Thinking ──

    func setThinkingLevel(_ level: ThinkingLevel, persist: Bool = false) async throws {
        try await waitForFocusedFullSubscriptionIfNeeded()
        try await send(.setThinkingLevel(level: level, persist: persist ? true : nil))
    }

    /// Sync thinking level from a session state update (connected/state messages).
    func syncThinkingLevel(from session: Session) {
        guard let levelStr = session.thinkingLevel,
              let level = ThinkingLevel(rawValue: levelStr),
              chatState.thinkingLevel != level else { return }
        chatState.thinkingLevel = level
    }

    private func waitForFocusedFullSubscriptionIfNeeded() async throws {
        guard let sessionId = focusedSessionId else {
            throw WebSocketError.notConnected
        }
        guard await waitForFocusedFullSubscription(sessionId: sessionId, timeout: .seconds(3)) else {
            throw WebSocketError.notConnected
        }
    }

    // ── Slash Commands ──

    func scheduleSlashCommandsRefresh(for session: Session, force: Bool) {
        chatState.slashCommandsTask?.cancel()
        chatState.slashCommandsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshSlashCommands(for: session, force: force)
        }
    }

    func handleSlashCommandsResult(
        requestId: String?,
        success: Bool,
        data: JSONValue?,
        error: String?,
        sessionId: String
    ) {
        // `chatState` holds the focused session's list; another session's answer is not it.
        guard isFocusedSession(sessionId) else { return }

        if let expectedRequestId = chatState.slashCommandsRequestId,
           let requestId,
           requestId != expectedRequestId {
            return
        }

        defer { chatState.slashCommandsRequestId = nil }

        // The list stays as it was; the slash panel asks again the next time it opens empty.
        guard success else {
            ClientLog.warning("SlashCommands", "get_commands failed", metadata: [
                "sessionId": sessionId,
                "error": error ?? "unknown",
            ])
            return
        }

        chatState.slashCommands = Self.parseSlashCommands(from: data)

        if let session = sessionStore.sessions.first(where: { $0.id == sessionId }) {
            chatState.slashCommandsCacheKey = slashCommandCacheKey(for: session)
        } else {
            chatState.slashCommandsCacheKey = nil
        }
    }

    // ── Session Commands ──

    func reloadResources() async throws {
        _ = try await sendCommandAwaitingResult(command: "reload") { requestId in
            .reload(requestId: requestId)
        }
    }

    /// Renames `sessionId`, never whichever session holds focus at send time.
    /// A rename can finish seconds after it starts, often after the user opened another
    /// session; a focus-following send renamed that other session.
    /// The focused stream carries the rename only when bound to this session (the
    /// server rejects a mismatched envelope if focus moves mid-send); otherwise the
    /// session-addressed HTTP command does.
    func setSessionName(
        _ name: String,
        sessionId: String,
        routeScope: SessionRouteScope? = nil
    ) async throws {
        let message = ClientMessage.setSessionName(name: name)
        if isFocusedSession(sessionId) {
            try await sender.dispatchSend(message, sessionIdOverride: sessionId)
            return
        }
        guard let resolvedScope = routeScope ?? sessionStore.routeScope(for: sessionId), let apiClient else {
            throw WebSocketError.notConnected
        }
        try await apiClient.sendSessionCommand(scope: resolvedScope, sessionId: sessionId, message: message)
    }

    func compact(instructions: String? = nil) async throws {
        try await send(.compact(customInstructions: instructions, requestId: UUID().uuidString))
    }

    func prepareShareSession(
        redactionPolicy: ShareSessionRedactionPolicy? = nil
    ) async throws -> ShareSessionPrepareResult? {
        let startedAtMs = ChatSessionTelemetry.nowMs()
        let policy = redactionPolicy?.normalized
        let reported = (policy ?? .recommended).normalized
        let sessionId = focusedSessionId
        let workspaceId = sessionId.flatMap { sessionStore.workspaceId(for: $0) }
        func record(parsed: ShareSessionPrepareResult?, failure: ShareSessionRequestError?) {
            Telemetry.record(
                AppSharePrepare(
                    durationMs: Double(max(0, ChatSessionTelemetry.nowMs() - startedAtMs)),
                    findings: parsed.map { $0.findings.count },
                    replacements: parsed.map { $0.redaction?.totalReplacements ?? 0 },
                    blocked: parsed?.blocked,
                    canPublish: parsed?.canPublish,
                    redactEmails: reported.emails,
                    redactPhones: reported.phones,
                    redactUserPaths: reported.userPaths,
                    redactIpAddresses: reported.ipAddresses,
                    redactJwtBearer: reported.jwtAndBearer,
                    redactNames: reported.namesHeuristic,
                    redactSkills: reported.skills,
                    status: failure == nil ? .ok : .error,
                    errorKind: failure.map(TelemetryErrorKind.classify)
                ),
                sessionId: sessionId,
                workspaceId: workspaceId
            )
        }

        do {
            let data = try await sendCommandAwaitingResult(command: "share_session") { requestId in
                .shareSession(
                    action: .prepare,
                    redactionPolicy: policy,
                    requestId: requestId
                )
            }
            let parsed = Self.parseShareSessionPrepareResult(from: data)
            record(parsed: parsed, failure: nil)
            return parsed
        } catch let commandError as CommandRequestError {
            let normalized = Self.normalizeShareSessionError(commandError)
            record(parsed: nil, failure: normalized)
            throw normalized
        }
    }

    func shareSession(
        redactionPolicy: ShareSessionRedactionPolicy? = nil
    ) async throws -> SharedSessionPublishResult? {
        let startedAtMs = ChatSessionTelemetry.nowMs()
        let policy = redactionPolicy?.normalized
        let reported = (policy ?? .recommended).normalized
        let sessionId = focusedSessionId
        let workspaceId = sessionId.flatMap { sessionStore.workspaceId(for: $0) }
        func record(parsed: SharedSessionPublishResult?, failure: ShareSessionRequestError?) {
            Telemetry.record(
                AppSharePublish(
                    durationMs: Double(max(0, ChatSessionTelemetry.nowMs() - startedAtMs)),
                    findings: parsed.map { $0.redaction?.findings.count ?? 0 },
                    replacements: parsed.map { $0.redaction?.totalReplacements ?? 0 },
                    redactEmails: reported.emails,
                    redactPhones: reported.phones,
                    redactUserPaths: reported.userPaths,
                    redactIpAddresses: reported.ipAddresses,
                    redactJwtBearer: reported.jwtAndBearer,
                    redactNames: reported.namesHeuristic,
                    redactSkills: reported.skills,
                    status: failure == nil ? .ok : .error,
                    errorKind: failure.map(TelemetryErrorKind.classify)
                ),
                sessionId: sessionId,
                workspaceId: workspaceId
            )
        }

        do {
            let data = try await sendCommandAwaitingResult(command: "share_session") { requestId in
                .shareSession(
                    action: .publish,
                    redactionPolicy: policy,
                    requestId: requestId
                )
            }
            let parsed = Self.parseShareSessionPublishResult(from: data)
            record(parsed: parsed, failure: nil)
            return parsed
        } catch let commandError as CommandRequestError {
            let normalized = Self.normalizeShareSessionError(commandError)
            record(parsed: nil, failure: normalized)
            throw normalized
        }
    }

    func getSessionStats() async throws -> SessionStatsSnapshot? {
        let data = try await sendCommandAwaitingResult(command: "get_session_stats") { requestId in
            .getSessionStats(requestId: requestId)
        }
        return Self.parseSessionStats(from: data)
    }

    /// The text of one row of the stats' `promptSections`.
    func getPromptSection(key: String) async throws -> String {
        let data = try await sendCommandAwaitingResult(command: "get_prompt_section") { requestId in
            .getPromptSection(key: key, requestId: requestId)
        }
        guard let text = data?.objectValue?["text"]?.stringValue else {
            throw CommandRequestError.rejected(command: "get_prompt_section", reason: "no text")
        }
        return text
    }

    // MARK: - Internal Helpers

    func slashCommandCacheKey(for session: Session) -> String {
        "\(session.id)|\(session.workspaceId ?? "")"
    }

    func refreshSlashCommands(for session: Session, force: Bool) async {
        let cacheKey = slashCommandCacheKey(for: session)
        if !force,
           chatState.slashCommandsCacheKey == cacheKey,
           !chatState.slashCommands.isEmpty {
            return
        }

        let requestId = UUID().uuidString
        chatState.slashCommandsRequestId = requestId

        do {
            try await send(.getCommands(requestId: requestId))
        } catch {
            chatState.slashCommandsRequestId = nil
        }
    }

    static func normalizeShareSessionError(_ error: CommandRequestError) -> ShareSessionRequestError {
        switch error {
        case .timeout:
            return .timedOut
        case .rejected(_, let reason):
            let envelope = parseShareErrorEnvelope(reason)
            return .failed(shareErrorMessage(code: envelope.code, fallback: envelope.message))
        }
    }

    static func parseShareErrorEnvelope(_ reason: String?) -> (code: String?, message: String?) {
        guard let reason else { return (nil, nil) }
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[share:"),
              let closeBracket = trimmed.firstIndex(of: "]") else {
            return (nil, trimmed.isEmpty ? nil : trimmed)
        }

        let codeStart = trimmed.index(trimmed.startIndex, offsetBy: "[share:".count)
        let rawCode = String(trimmed[codeStart..<closeBracket]).trimmingCharacters(in: .whitespacesAndNewlines)

        let messageStart = trimmed.index(after: closeBracket)
        let rawMessage = String(trimmed[messageStart...]).trimmingCharacters(in: .whitespacesAndNewlines)

        return (
            rawCode.isEmpty ? nil : rawCode,
            rawMessage.isEmpty ? nil : rawMessage
        )
    }

    static func shareErrorMessage(code: String?, fallback: String?) -> String {
        switch code {
        case "gh_not_installed":
            return "Server is missing GitHub CLI (gh). Install it and try again."
        case "gh_not_authenticated":
            return "GitHub CLI is not logged in on the server. Run 'gh auth login' and retry."
        case "share_timeout":
            return "Share request timed out. Please try again."
        case "share_secret_detected":
            return fallback ?? "Share blocked because potential secrets were detected."
        case "session_not_persisted":
            return "This session cannot be shared yet because it has no persisted session file."
        case "gist_create_failed":
            return fallback ?? "Failed to create GitHub gist. Check server auth and network."
        case "gist_parse_failed":
            return fallback ?? "Share upload completed but the server could not parse gist metadata."
        default:
            return fallback ?? "Share failed."
        }
    }

    static func parseShareSessionPrepareResult(from data: JSONValue?) -> ShareSessionPrepareResult? {
        guard let object = data?.objectValue,
              object["phase"]?.stringValue == "prepared" else {
            return nil
        }

        let canPublish = object["canPublish"]?.boolValue ?? false
        let scan = object["scan"]?.objectValue
        let blocked = scan?["blocked"]?.boolValue ?? false
        let findings = scan?["findings"]?.arrayValue?.compactMap { value -> ShareSessionScanFinding? in
            guard let finding = value.objectValue,
                  let kind = finding["kind"]?.stringValue,
                  !kind.isEmpty else {
                return nil
            }
            let count = parseInt(finding["count"]) ?? 0
            return ShareSessionScanFinding(kind: kind, count: count)
        } ?? []

        let artifactBytes = parseInt(object["artifact"]?.objectValue?["bytes"])

        return ShareSessionPrepareResult(
            canPublish: canPublish,
            blocked: blocked,
            findings: findings,
            artifactBytes: artifactBytes,
            redaction: parseShareSessionRedactionReport(from: data)
        )
    }

    static func parseShareSessionRedactionPolicy(from value: JSONValue?) -> ShareSessionRedactionPolicy? {
        guard let object = value?.objectValue else { return nil }

        func bool(_ key: String, fallback: Bool) -> Bool {
            object[key]?.boolValue ?? fallback
        }

        return ShareSessionRedactionPolicy(
            secrets: true,
            emails: bool("emails", fallback: ShareSessionRedactionPolicy.recommended.emails),
            phones: bool("phones", fallback: ShareSessionRedactionPolicy.recommended.phones),
            userPaths: bool("userPaths", fallback: ShareSessionRedactionPolicy.recommended.userPaths),
            ipAddresses: bool("ipAddresses", fallback: ShareSessionRedactionPolicy.recommended.ipAddresses),
            jwtAndBearer: bool("jwtAndBearer", fallback: ShareSessionRedactionPolicy.recommended.jwtAndBearer),
            namesHeuristic: bool("namesHeuristic", fallback: ShareSessionRedactionPolicy.recommended.namesHeuristic),
            skills: bool("skills", fallback: ShareSessionRedactionPolicy.recommended.skills)
        )
    }

    static func parseShareSessionRedactionReport(from data: JSONValue?) -> ShareSessionRedactionReport? {
        guard let object = data?.objectValue,
              let redactionObject = object["redaction"]?.objectValue else {
            return nil
        }

        let totalReplacements = parseInt(redactionObject["totalReplacements"]) ?? 0
        let findings = redactionObject["findings"]?.arrayValue?.compactMap { value -> ShareSessionRedactionFinding? in
            guard let finding = value.objectValue,
                  let kind = finding["kind"]?.stringValue,
                  !kind.isEmpty else {
                return nil
            }

            let count = parseInt(finding["count"]) ?? 0
            let replacement = finding["replacement"]?.stringValue ?? "[REDACTED]"
            let samples = finding["samples"]?.arrayValue?.compactMap { sample in
                sample.stringValue
            } ?? []

            return ShareSessionRedactionFinding(
                kind: kind,
                count: count,
                replacement: replacement,
                samples: samples
            )
        } ?? []

        return ShareSessionRedactionReport(
            policy: parseShareSessionRedactionPolicy(from: redactionObject["policy"]),
            totalReplacements: totalReplacements,
            findings: findings
        )
    }

    static func parseShareSessionPublishResult(from data: JSONValue?) -> SharedSessionPublishResult? {
        guard let link = parseSharedSessionLink(from: data) else {
            return nil
        }

        return SharedSessionPublishResult(
            link: link,
            redaction: parseShareSessionRedactionReport(from: data)
        )
    }

    static func parseSharedSessionLink(from data: JSONValue?) -> SharedSessionLink? {
        guard let object = data?.objectValue else {
            return nil
        }

        let shareObject = object["share"]?.objectValue
        let providerRef = shareObject?["providerRef"]?.objectValue

        let shareURLRaw = object["shareUrl"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? shareObject?["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        let gistURLRaw = object["gistUrl"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? providerRef?["gistUrl"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        let gistIDRaw = object["gistId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? providerRef?["gistId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let shareURLRaw, !shareURLRaw.isEmpty,
              let gistURLRaw, !gistURLRaw.isEmpty,
              let gistIDRaw, !gistIDRaw.isEmpty else {
            return nil
        }

        return SharedSessionLink(
            shareURL: shareURLRaw,
            gistURL: gistURLRaw,
            gistID: gistIDRaw
        )
    }

    static func parseSessionStats(from data: JSONValue?) -> SessionStatsSnapshot? {
        SessionStatsParser.parse(data)
    }

    private static func parseInt(_ value: JSONValue?) -> Int? {
        if let number = value?.numberValue {
            return Int(number)
        }
        if let string = value?.stringValue {
            return Int(string)
        }
        return nil
    }

    static func parseSlashCommands(from data: JSONValue?) -> [SlashCommand] {
        guard let commandValues = data?.objectValue?["commands"]?.arrayValue else {
            return []
        }

        var deduped: [String: SlashCommand] = [:]
        for value in commandValues {
            guard let command = SlashCommand(value) else { continue }
            let key = command.name.lowercased()
            if deduped[key] == nil {
                deduped[key] = command
            }
        }

        return deduped.values.sorted { lhs, rhs in
            let lhsName = lhs.name.lowercased()
            let rhsName = rhs.name.lowercased()
            if lhsName == rhsName {
                return lhs.source.sortRank < rhs.source.sortRank
            }
            return lhsName < rhsName
        }
    }
}
