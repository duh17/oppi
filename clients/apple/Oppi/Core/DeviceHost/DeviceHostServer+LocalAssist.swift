import Foundation
import OSLog

private let assistLogger = Logger(subsystem: AppIdentifiers.subsystem, category: "DeviceHost.LocalAssist")

/// The built-in `composer-suggestions` and `auto-name` slots on This iPhone: their Extensions rows
/// and switches, the session title on a first message, and suggestions after a reply. Both run
/// only Apple's on-device model, only while switched on, and never fall back to the session's model.
extension DeviceHostServer {
    // MARK: - Extensions routes

    /// `GET /server/resources/extensions`, `GET …/extensions/:id`, and `PUT …/extensions/:id/enabled`.
    /// No Pi extensions run on this device (`surfaces.piExtensions` is false), so the workspace
    /// `GET /extensions` is not served.
    func handleBuiltInPluginRoute(
        method: String,
        segments: [String],
        plugins: Bool,
        body: Data?
    ) -> DeviceHostHTTPResponse? {
        switch (method, segments) {
        case ("GET", ["server", "resources", "extensions"]):
            // Plugin-only rows come only with `plugins=true`, as on a server.
            let rows = plugins ? DeviceHostBuiltInPlugin.allCases.map(localAssist.row) : []
            return .json(200, value: ServerExtensionCatalog(extensions: rows))

        case ("GET", let parts) where parts.count == 4 && parts.starts(with: ["server", "resources", "extensions"]):
            guard let plugin = DeviceHostBuiltInPlugin(rawValue: parts[3]) else {
                return .error(404, message: "Extension not found")
            }
            return .json(200, value: ServerExtensionDetail(summary: localAssist.row(plugin)))

        case ("PUT", let parts) where parts.count == 5 && parts.starts(with: ["server", "resources", "extensions"]) && parts[4] == "enabled":
            struct Body: Decodable { let enabled: Bool }
            guard let plugin = DeviceHostBuiltInPlugin(rawValue: parts[3]) else {
                return .error(404, message: "Extension not found")
            }
            guard let body, let decoded = try? JSONDecoder().decode(Body.self, from: body) else {
                return .error(400, message: "Request body must be { enabled: boolean }")
            }
            do {
                try localAssist.setEnabled(plugin, decoded.enabled)
            } catch {
                return .error(500, message: error.localizedDescription)
            }
            return .json(200, value: localAssist.row(plugin))

        default:
            return nil
        }
    }

    // MARK: - Prompt entry and session title

    /// Every prompt into a session: submits it, then titles a still unnamed session from its
    /// first message (`auto-name`). The session is claimed before the prompt's first await, so
    /// prompts racing into a new session make one title call.
    func submitPrompt(sessionId: String, text: String, requestId: String, whenBusy: String? = nil) async throws {
        // The turn the suggestions in flight are for is no longer the last.
        localAssist.cancelSuggestions(sessionId: sessionId)
        let before = try await runtime.sessionSummary(id: sessionId)
        let titles = before.map { $0.firstMessage == nil && $0.isUnnamed } == true
            && localAssist.runs(.autoName)
            && localAssist.claimTitle(sessionId: sessionId)
        do {
            try await runtime.prompt(sessionId: sessionId, text: text, requestId: requestId, whenBusy: whenBusy)
        } catch {
            if titles { localAssist.releaseTitle(sessionId: sessionId) }
            throw error
        }
        guard titles, let request = SessionTitleContract.bundled.request(firstMessage: text) else { return }
        let backend = localAssist.backend
        localAssist.trackTitle(Task { [weak self] in
            let reply: LocalAssistReply
            do {
                reply = try await LocalAssist.respond(using: backend, to: request)
            } catch {
                assistLogger.notice("No session title: \(String(describing: error), privacy: .public)")
                return
            }
            // As auto-name: a reply that used the whole cap answered the message instead of titling it.
            guard !reply.hitTokenLimit else {
                assistLogger.notice("No session title: the model ran to its token cap instead of titling")
                return
            }
            guard let title = SessionTitleContract.normalize(reply.text) else {
                assistLogger.notice("No session title: the model reply normalized to nothing")
                return
            }
            await self?.applyGeneratedSessionName(sessionId: sessionId, title: title)
        }, sessionId: sessionId)
    }

    /// Names the session unless it was named meanwhile (checked and set in one runtime step), the
    /// switch went off, or the call was cancelled.
    private func applyGeneratedSessionName(sessionId: String, title: String) async {
        guard !Task.isCancelled, localAssist.enabled.contains(.autoName),
              let updated = try? await runtime.nameSessionIfUnnamed(id: sessionId, name: title) else { return }
        let session = announceSessionName(updated)
        broadcastSessionFrame(Self.stateFrame(session: session), sessionId: sessionId)
    }

    /// Renames the session and tells every app event stream (`session_summary`). Nil when the
    /// session is gone.
    func applySessionName(sessionId: String, name: String) async -> Session? {
        guard let updated = try? await runtime.renameSession(id: sessionId, name: name) else { return nil }
        return announceSessionName(updated)
    }

    private func announceSessionName(_ updated: DeviceRuntimeSessionSummary) -> Session {
        let session = updated.makeSession(workspaceName: workspaceName(for: updated.workspaceId))
        broadcastAppEvent(Self.appSessionSummaryFrame(session: session, emittedAt: Date.nowMs()))
        return session
    }

    // MARK: - Composer suggestions

    /// After a run that ended without failure, on a session a chat is attached to: one side call on
    /// the turn it ended with, which the runtime shows in the conversation's `oppi.extension-ui`
    /// `suggestions` while that turn is still the newest, as the server's `composer-suggestions`
    /// plugin does. A detached session gets none: reading its turn would reopen the runtime the run
    /// just closed, and no chat would show them. A newer run's call replaces this one's.
    func suggestAfterRun(session: Session) {
        let sessionId = session.id
        guard localAssist.runs(.composerSuggestions),
              sessionSockets.values.contains(where: { $0.sessionId == sessionId && $0.attached }) else {
            localAssist.cancelSuggestions(sessionId: sessionId)
            return
        }
        let backend = localAssist.backend
        localAssist.trackSuggestions(Task { [weak self] in
            guard let self,
                  let transcript = try? await self.runtime.sessionTranscript(id: sessionId),
                  let after = transcript.entries.last?.id,
                  // The device host opens no dialogs: no tool on This iPhone asks the person.
                  let turn = DeviceHostLocalAssist.suggestionTurn(
                      entries: transcript.entries,
                      isSubagent: session.parentSessionId != nil,
                      hasPendingDialog: false
                  ) else { return }
            let reply: LocalAssistReply
            do {
                reply = try await LocalAssist.respond(using: backend, to: ComposerSuggestionContract.bundled.request(for: turn))
            } catch {
                // A context window overflow too: no chips, and no retry with less.
                assistLogger.notice("No composer suggestions: \(String(describing: error), privacy: .public)")
                return
            }
            let items = ComposerSuggestionContract.parse(reply.text)
            guard !items.isEmpty else {
                let trimmed = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let why = trimmed.isEmpty ? "an empty reply"
                    : trimmed.wholeMatch(of: /none\.?/.ignoresCase()) != nil ? "NONE"
                    : "a reply that parsed to no suggestions"
                assistLogger.notice("No composer suggestions: the model returned \(why, privacy: .public)")
                return
            }
            await self.showSuggestions(items, after: after, sessionId: sessionId)
        }, sessionId: sessionId)
    }

    private func showSuggestions(_ items: [String], after: Int, sessionId: String) async {
        guard !Task.isCancelled, localAssist.enabled.contains(.composerSuggestions) else { return }
        do {
            _ = try await runtime.suggest(sessionId: sessionId, items: items, after: after)
        } catch {
            assistLogger.notice("No composer suggestions: \(error.localizedDescription, privacy: .public)")
        }
    }
}
