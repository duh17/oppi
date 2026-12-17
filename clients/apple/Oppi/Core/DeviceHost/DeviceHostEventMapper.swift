import Foundation

/// Wire-ready output produced by `DeviceHostEventMapper` for one raw pi-durable `view` event.
struct DeviceHostMappedOutput: Sendable, Equatable {
    /// Frames sent over `/workspaces/:wid/sessions/:sid/stream` (each decodes as `ServerMessage`).
    var sessionFrames: [JSONValue] = []
    /// Frames sent over `/app/events/stream` (each decodes as `AppEventMessage`).
    var appEvents: [JSONValue] = []
    /// A run settled without a failure or abort: the moment a server's `afterRun` hooks see.
    var answeredRunEnded = false
}

/// Stateful per-session translator from pi-durable `view` events to Oppi's canonical durable
/// conversation stream (`snapshot`/`update`) and lifecycle messages (`agent_start`, `agent_end`,
/// `agent_settled`, `state`, `session_summary`, `error`).
///
/// Mirrors `server/src/durable-conversation-view.ts`, `server/src/durable-tool-result-content.ts`,
/// and `server/src/durable-classic-events.ts` without altering the wire protocol.
struct DeviceHostEventMapper: Sendable {
    private struct RunIdentity: Sendable, Equatable {
        let taskId: Int?
        let firstInput: Int?
        let inputsCount: Int
    }

    private struct CommittedToolCall: Sendable {
        let name: String
        let arguments: [String: JSONValue]
    }

    private struct SessionState: Sendable {
        var conversationId: Int
        var isRunning = false
        var lastRun: RunIdentity?
        var lastRunFailureTaskId: Int?
        var liveDoc: JSONValue = .object([:])
        var seenEntries: [Int: String] = [:]
        var committedToolCalls: [String: CommittedToolCall] = [:]
        /// The composer suggestions of `oppi.extension-ui`, for the turn that ended with entry `after`.
        var suggestions: (after: Int, items: [String])?

        /// Drops suggestions whose turn is no longer the newest entry (the server's
        /// `dropStaleComposerSuggestions`). True when it dropped them.
        mutating func dropStaleSuggestions() -> Bool {
            guard let suggestions, seenEntries.keys.max() != suggestions.after else { return false }
            self.suggestions = nil
            return true
        }
    }

    private var states: [String: SessionState] = [:]

    mutating func seedSession(
        sessionId: String,
        conversationId: Int,
        entries: [ConversationEntryView] = [],
        isRunning: Bool = false,
        liveDoc: JSONValue = .object([:])
    ) {
        var state = states[sessionId] ?? SessionState(conversationId: conversationId)
        state.conversationId = conversationId
        let projectedEntries = Self.projectEntries(entries)
        for entry in projectedEntries {
            state.seenEntries[entry.id] = Self.fingerprint(entry)
            Self.recordCommittedToolCalls(from: entry, into: &state.committedToolCalls)
        }
        let liveRun = Self.runIdentity(from: liveDoc)
        state.isRunning = isRunning || liveRun != nil
        if let liveRun {
            state.lastRun = liveRun
        }
        if let failureTaskId = Self.runFailureTaskId(from: liveDoc) {
            state.lastRunFailureTaskId = failureTaskId
        }
        state.liveDoc = liveDoc
        _ = state.dropStaleSuggestions()
        states[sessionId] = state
    }

    mutating func removeSession(_ sessionId: String) {
        states.removeValue(forKey: sessionId)
    }

    // MARK: - oppi.extension-ui (mirrors server/src/durable-ui.ts `DurableUIClientDoc`)

    /// The session's `oppi.extension-ui` client view, for a snapshot.
    func extensionUIDoc(sessionId: String) -> JSONValue {
        Self.extensionUIView(suggestions: states[sessionId]?.suggestions?.items ?? [])
    }

    /// Shows `items` as the session's composer suggestions for the turn that ended with entry
    /// `after` and returns the update frame; nil, changing nothing, when `after` is no longer the
    /// newest entry (the server's `setComposerSuggestions`).
    mutating func setSuggestions(_ items: [String], after: Int, sessionId: String) -> JSONValue? {
        guard var state = states[sessionId], state.seenEntries.keys.max() == after else { return nil }
        state.suggestions = items.isEmpty ? nil : (after, items)
        states[sessionId] = state
        return Self.updateFrame(
            conversationId: state.conversationId,
            entries: nil,
            docs: [Self.extensionUIDocKind: Self.replaceOps(Self.extensionUIView(suggestions: items))]
        )
    }

    static let extensionUIDocKind = "oppi.extension-ui"

    /// The client view: no requests or notifications on this device, and `suggestions` only when
    /// there are some.
    static func extensionUIView(suggestions: [String]) -> JSONValue {
        var view: [String: JSONValue] = ["requests": .object([:]), "notifications": .object([:])]
        if !suggestions.isEmpty {
            view["suggestions"] = .array(suggestions.map { .object(["text": .string($0)]) })
        }
        return .object(view)
    }

    private static func replaceOps(_ value: JSONValue) -> JSONValue {
        .array([.array([.string("r"), value])])
    }

    /// Translate one raw `(name, json)` event into wire-ready Oppi protocol frames.
    mutating func map(
        _ event: DeviceRuntimeEvent,
        session: Session,
        conversationId: Int,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000).rounded())
    ) -> DeviceHostMappedOutput {
        var state = states[event.sessionId] ?? SessionState(
            conversationId: conversationId,
            isRunning: session.status.isRunning
        )
        state.conversationId = conversationId
        defer { states[event.sessionId] = state }

        switch event.name {
        case "view", "conversation_view", "pi.live":
            let payload = Self.parseJSONObject(event.json)
            return mapViewEvent(payload: payload, state: &state, session: session, nowMs: nowMs)

        case "first-partial", "faux-hang":
            // Diagnostic events emitted by PiDeviceKit; never sent on wire.
            return DeviceHostMappedOutput()

        default:
            return DeviceHostMappedOutput()
        }
    }

    // MARK: - View event mapping

    private func mapViewEvent(
        payload: [String: JSONValue],
        state: inout SessionState,
        session: Session,
        nowMs: Int64
    ) -> DeviceHostMappedOutput {
        var output = DeviceHostMappedOutput()

        // Project incoming entries and send only new or changed ones.
        var changedEntries: [ConversationEntryView] = []
        if let rawEntries = payload["entries"],
           let decoded = Self.decode([ConversationEntryView].self, from: rawEntries) {
            let projected = Self.projectEntries(decoded)
            for entry in projected {
                Self.recordCommittedToolCalls(from: entry, into: &state.committedToolCalls)
                let fingerprint = Self.fingerprint(entry)
                if state.seenEntries[entry.id] != fingerprint {
                    state.seenEntries[entry.id] = fingerprint
                    changedEntries.append(entry)
                }
            }
        }

        // Docs from view payload (`docs["pi.live"]`, `docs["pi.inbox"]`, or legacy top-level `live`).
        var docOps: [String: JSONValue] = [:]
        var nextLive: JSONValue?
        let docs = payload["docs"]?.objectValue
        if let rawLive = docs?["pi.live"] ?? payload["live"] {
            let projectedLive = Self.projectLiveDoc(rawLive, committedCalls: state.committedToolCalls)
            docOps["pi.live"] = .array([.array([.string("r"), projectedLive])])
            nextLive = projectedLive
        }
        if let rawInbox = docs?["pi.inbox"] {
            let projectedInbox = Self.projectInboxDoc(rawInbox)
            docOps["pi.inbox"] = .array([.array([.string("r"), projectedInbox])])
        }
        // The next entry (the person's next message, say) takes the suggestions down.
        if state.dropStaleSuggestions() {
            docOps[Self.extensionUIDocKind] = Self.replaceOps(Self.extensionUIView(suggestions: []))
        }

        if let nextLive {
            state.liveDoc = nextLive
        }

        let wasRunning = state.isRunning
        let wasRun = state.lastRun

        let nowRun: RunIdentity?
        let nowRunning: Bool
        if let nextLive {
            nowRun = Self.runIdentity(from: nextLive)
            nowRunning = nowRun != nil
        } else {
            nowRun = wasRun
            nowRunning = wasRunning
        }

        let runChanged = nextLive != nil && !Self.sameRun(wasRun, nowRun)
        let failure = nextLive?.objectValue?["runFailure"]?.objectValue
        let failureTaskId = Self.runFailureTaskId(from: nextLive)
        let isNewFailure: Bool
        if let failure {
            if let failureTaskId {
                isNewFailure = failureTaskId != state.lastRunFailureTaskId
            } else {
                isNewFailure = failure["reason"]?.stringValue != nil && (wasRunning || !nowRunning)
            }
        } else {
            isNewFailure = false
        }

        // Detect runs that started, ended, transitioned back-to-back, or folded completely inside
        // one view watch tick (e.g. fast missing-key failure or fast answer).
        let previousRunEnded = (wasRunning && !nowRunning) || (wasRunning && nowRunning && runChanged)
        let foldedFailureEnded = !previousRunEnded && isNewFailure && !nowRunning
        let foldedAnswerEnded = !previousRunEnded && !isNewFailure && !wasRunning && !nowRunning
            && changedEntries.contains(where: Self.isAssistantEntry)
        let anyRunEnded = previousRunEnded || foldedFailureEnded || foldedAnswerEnded
        let newRunStarted = (!wasRunning && nowRunning) || (wasRunning && nowRunning && runChanged)

        state.isRunning = nowRunning
        if nextLive != nil {
            state.lastRun = nowRun
        }
        if let failureTaskId {
            state.lastRunFailureTaskId = failureTaskId
        }

        let nowDate = Date(timeIntervalSince1970: Double(nowMs) / 1000)
        let lastPreview = Self.extractLastText(from: changedEntries)

        if !wasRunning, nowRunning {
            output.sessionFrames.append(.object(["type": .string("agent_start")]))
            let busySession = Self.sessionWithLifecycle(
                session,
                status: .busy,
                lastActivity: nowDate,
                lastMessage: lastPreview
            )
            output.sessionFrames.append(Self.stateFrame(session: busySession))
            output.appEvents.append(Self.appSessionSummaryFrame(session: busySession, emittedAt: nowMs))
        }

        if !changedEntries.isEmpty || !docOps.isEmpty {
            output.sessionFrames.append(Self.updateFrame(
                conversationId: state.conversationId,
                entries: changedEntries.isEmpty ? nil : changedEntries,
                docs: docOps.isEmpty ? nil : docOps
            ))
        }

        if anyRunEnded {
            if isNewFailure,
               let failure,
               let reason = failure["reason"]?.stringValue,
               reason != "aborted" {
                let detail = failure["detail"]?.stringValue ?? reason
                output.sessionFrames.append(.object([
                    "type": .string("error"),
                    "error": .string(detail),
                    "code": .string(reason),
                    "fatal": .bool(false),
                ]))
            }
            output.sessionFrames.append(.object(["type": .string("agent_end")]))
            if !nowRunning {
                output.answeredRunEnded = !isNewFailure
                output.sessionFrames.append(.object(["type": .string("agent_settled")]))
                let readySession = Self.sessionWithLifecycle(
                    session,
                    status: .ready,
                    lastActivity: nowDate,
                    lastMessage: lastPreview
                )
                output.sessionFrames.append(Self.stateFrame(session: readySession))
                output.appEvents.append(Self.appSessionSummaryFrame(session: readySession, emittedAt: nowMs))
            }
        }

        // Back-to-back run folded into the same view tick: announce the next run after ending the previous one.
        if wasRunning, newRunStarted {
            output.sessionFrames.append(.object(["type": .string("agent_start")]))
            let busySession = Self.sessionWithLifecycle(
                session,
                status: .busy,
                lastActivity: nowDate,
                lastMessage: lastPreview
            )
            output.sessionFrames.append(Self.stateFrame(session: busySession))
            output.appEvents.append(Self.appSessionSummaryFrame(session: busySession, emittedAt: nowMs))
        }

        return output
    }

    // MARK: - Run identity (mirrors server/src/durable-classic-events.ts:117-122)

    private static func runIdentity(from liveDoc: JSONValue?) -> RunIdentity? {
        guard let run = liveDoc?.objectValue?["run"]?.objectValue else { return nil }
        let taskId = run["taskId"]?.numberValue.map(Int.init)
        let inputs = run["inputs"]?.arrayValue ?? []
        let firstInput = inputs.first?.numberValue.map(Int.init)
        return RunIdentity(taskId: taskId, firstInput: firstInput, inputsCount: inputs.count)
    }

    private static func sameRun(_ was: RunIdentity?, _ now: RunIdentity?) -> Bool {
        guard let was, let now else { return was == nil && now == nil }
        if let first = now.firstInput {
            return first == was.firstInput
        }
        return was.inputsCount > 0 || now.taskId == was.taskId
    }

    private static func runFailureTaskId(from liveDoc: JSONValue?) -> Int? {
        liveDoc?.objectValue?["runFailure"]?.objectValue?["taskId"]?.numberValue.map(Int.init)
    }

    private static func isAssistantEntry(_ entry: ConversationEntryView) -> Bool {
        entry.model?.contains { $0.objectValue?["role"]?.stringValue == "assistant" } ?? false
    }

    // MARK: - Client projection (mirrors server/src/durable-conversation-view.ts)

    private static let clientMessageFields: [String: [String]] = [
        "user": ["role", "content", "timestamp"],
        "assistant": ["role", "content", "timestamp", "stopReason", "errorMessage"],
        "toolResult": ["role", "content", "timestamp", "toolCallId", "toolName", "isError", "details"],
        "system": ["role", "timestamp"],
    ]

    private static let clientBlockFields: [String: [String]] = [
        "text": ["type", "text"],
        "thinking": ["type", "thinking"],
        "toolCall": ["type", "id", "name", "arguments"],
        "image": ["type", "data", "mimeType", "attachment"],
    ]

    static func projectEntries(_ entries: [ConversationEntryView]) -> [ConversationEntryView] {
        entries.map(projectEntry)
    }

    /// Trims messages/blocks to client-visible fields, resolves `partialJson` into `arguments`,
    /// strips model-only `<harness>` diagnostics, and attaches mobile tool call/result renderers.
    static func projectEntry(_ entry: ConversationEntryView) -> ConversationEntryView {
        var entry = entry
        guard let model = entry.model else { return entry }

        var projectedModel: [JSONValue] = []
        projectedModel.reserveCapacity(model.count)
        var calls = entry.toolCalls ?? [:]

        for rawMessage in model {
            let projectedMessage = Self.projectMessage(rawMessage)
            projectedModel.append(projectedMessage)

            guard let object = projectedMessage.objectValue,
                  let role = object["role"]?.stringValue else { continue }

            // PiDeviceKit's projection may already carry `toolResult.nestedCalls` (the server's own
            // nested-call projection); the renderers' presentation joins it here, once.
            if role == "toolResult", entry.toolResult?.outputAvailability == nil {
                let toolName = object["toolName"]?.stringValue ?? ""
                let isError = object["isError"]?.boolValue == true
                let details = object["details"]?.objectValue
                let segments = Self.toolResultSegments(name: toolName, details: details, isError: isError)
                var view = entry.toolResult ?? ConversationToolResultView()
                view.resultSegments = segments.isEmpty ? nil : segments
                view.outputAvailability = ToolOutputAvailability(complete: true)
                entry.toolResult = view
            } else if role == "assistant", let content = object["content"]?.arrayValue {
                for block in content {
                    guard let block = block.objectValue,
                          block["type"]?.stringValue == "toolCall",
                          let id = block["id"]?.stringValue, !id.isEmpty,
                          let name = block["name"]?.stringValue, !name.isEmpty else { continue }
                    let arguments = block["arguments"]?.objectValue ?? [:]
                    if let view = Self.toolCallView(name: name, arguments: arguments) {
                        var merged = calls[id] ?? ConversationToolCallView()
                        merged.callSegments = view.callSegments
                        calls[id] = merged
                    }
                }
            }
        }

        entry.model = projectedModel
        if !calls.isEmpty { entry.toolCalls = calls }
        return entry
    }

    /// Projects `pi.live` like `server/src/durable-conversation-view.ts:liveView`:
    /// trims `generation.message`, resolves `partialJson` into `arguments`, and populates
    /// `toolCalls` for both streaming generation tool calls and running `tools` slots.
    static func projectLiveDoc(_ rawLive: JSONValue) -> JSONValue {
        projectLiveDoc(rawLive, committedCalls: [:])
    }

    private static func projectLiveDoc(
        _ rawLive: JSONValue,
        committedCalls: [String: CommittedToolCall]
    ) -> JSONValue {
        guard var live = rawLive.objectValue else { return .object([:]) }
        var toolCalls = live["toolCalls"]?.objectValue ?? [:]

        if var generation = live["generation"]?.objectValue,
           let rawMessage = generation["message"] {
            let projectedMessage = Self.projectMessage(rawMessage)
            generation["message"] = projectedMessage
            live["generation"] = .object(generation)

            if let content = projectedMessage.objectValue?["content"]?.arrayValue {
                for block in content {
                    guard let block = block.objectValue,
                          block["type"]?.stringValue == "toolCall",
                          let id = block["id"]?.stringValue, !id.isEmpty,
                          let name = block["name"]?.stringValue, !name.isEmpty else { continue }
                    let arguments = block["arguments"]?.objectValue ?? [:]
                    if let view = Self.toolCallView(name: name, arguments: arguments),
                       let encoded = Self.mergeToolCallView(existing: toolCalls[id], segments: view) {
                        toolCalls[id] = encoded
                    }
                }
            }
        }

        if let slots = live["tools"]?.arrayValue {
            for slotValue in slots {
                guard let slot = slotValue.objectValue,
                      let callId = slot["callId"]?.stringValue, !callId.isEmpty,
                      let name = slot["name"]?.stringValue, !name.isEmpty else { continue }
                if let committed = committedCalls[callId] {
                    if let view = Self.toolCallView(name: name, arguments: committed.arguments),
                       let encoded = Self.mergeToolCallView(existing: toolCalls[callId], segments: view) {
                        toolCalls[callId] = encoded
                    }
                } else if toolCalls[callId]?.objectValue?["callSegments"] == nil {
                    if let view = Self.toolCallView(name: name, arguments: [:]),
                       let encoded = Self.mergeToolCallView(existing: toolCalls[callId], segments: view) {
                        toolCalls[callId] = encoded
                    }
                }
            }
        }

        if !toolCalls.isEmpty {
            live["toolCalls"] = .object(toolCalls)
        }
        return .object(live)
    }

    /// Projects `pi.inbox` into `{ steering: [...], followUp: [...] }` whether already projected
    /// (from `PiDeviceKit` JS) or raw `{ items: [...] }`.
    static func projectInboxDoc(_ rawInbox: JSONValue) -> JSONValue {
        guard let object = rawInbox.objectValue else {
            return .object(["steering": .array([]), "followUp": .array([])])
        }
        if object["steering"] != nil || object["followUp"] != nil {
            return .object([
                "steering": object["steering"] ?? .array([]),
                "followUp": object["followUp"] ?? .array([]),
            ])
        }
        var steering: [JSONValue] = []
        var followUp: [JSONValue] = []
        for rawItem in object["items"]?.arrayValue ?? [] {
            guard let item = rawItem.objectValue,
                  let mode = item["mode"]?.stringValue,
                  mode != "write" else { continue }
            let id = item["id"]?.stringValue
                ?? item["id"]?.numberValue.map { String(Int($0)) }
                ?? ""
            let message = Self.extractText(fromContent: item["content"]) ?? ""
            let queueItem: JSONValue = .object([
                "id": .string(id),
                "message": .string(message),
                "createdAt": .number(0),
            ])
            if mode == "steer" {
                steering.append(queueItem)
            } else {
                followUp.append(queueItem)
            }
        }
        return .object([
            "steering": .array(steering),
            "followUp": .array(followUp),
        ])
    }

    /// Extracts cumulative token usage and cost from `docs["pi.usage"]` (matching `durable-session-stats.ts`).
    static func extractUsage(from docs: [String: JSONValue]?) -> (tokens: TokenUsage, cost: Double)? {
        guard let usage = docs?["pi.usage"]?.objectValue else { return nil }
        var input = 0
        var output = 0
        var cacheRead = 0
        var cacheWrite = 0
        var cost = 0.0

        for bucketKey in ["models", "tools"] {
            guard let bucket = usage[bucketKey]?.objectValue else { continue }
            for entryValue in bucket.values {
                guard let entry = entryValue.objectValue else { continue }
                input += Int(entry["input"]?.numberValue ?? 0)
                output += Int(entry["output"]?.numberValue ?? 0)
                cacheRead += Int(entry["cacheRead"]?.numberValue ?? 0)
                cacheWrite += Int(entry["cacheWrite"]?.numberValue ?? 0)
                cost += entry["cost"]?.objectValue?["total"]?.numberValue ?? 0
            }
        }

        let tokens = TokenUsage(
            input: input,
            output: output,
            cacheRead: cacheRead > 0 ? cacheRead : nil,
            cacheWrite: cacheWrite > 0 ? cacheWrite : nil
        )
        return (tokens, cost)
    }

    private static func projectMessage(_ rawMessage: JSONValue) -> JSONValue {
        guard let record = rawMessage.objectValue,
              let role = record["role"]?.stringValue,
              let fields = Self.clientMessageFields[role] else {
            return rawMessage
        }
        var view: [String: JSONValue] = [:]
        for field in fields {
            if let value = record[field] {
                view[field] = value
            }
        }
        if let content = view["content"]?.arrayValue {
            var projectedBlocks = content.map(Self.projectBlock)
            if role == "toolResult" {
                projectedBlocks = Self.stripTrailingHarnessDiagnostics(projectedBlocks)
            }
            view["content"] = .array(projectedBlocks)
        }
        return .object(view)
    }

    private static func projectBlock(_ rawBlock: JSONValue) -> JSONValue {
        guard let record = rawBlock.objectValue,
              let type = record["type"]?.stringValue,
              let fields = Self.clientBlockFields[type] else {
            return rawBlock
        }
        var view: [String: JSONValue] = [:]
        for field in fields {
            if let value = record[field] {
                view[field] = value
            }
        }
        if type == "toolCall" {
            let resolvedArgs: [String: JSONValue]?
            if let args = record["arguments"]?.objectValue, !args.isEmpty {
                resolvedArgs = args
            } else if let partial = Self.arguments(fromPartialJson: record["partialJson"]?.stringValue) {
                resolvedArgs = partial
            } else {
                resolvedArgs = record["arguments"]?.objectValue
            }
            if let resolvedArgs {
                view["arguments"] = .object(resolvedArgs)
            } else {
                view.removeValue(forKey: "arguments")
            }
        }
        return .object(view)
    }

    /// Fallback guard for raw recorded/test tool results that bypassed `js/pi.ts`: strips a
    /// trailing `<harness>\n[info] ...\n</harness>` diagnostics block while preserving warn/error lines.
    private static func stripTrailingHarnessDiagnostics(_ blocks: [JSONValue]) -> [JSONValue] {
        guard let last = blocks.last?.objectValue,
              last["type"]?.stringValue == "text",
              let text = last["text"]?.stringValue,
              text.hasPrefix("<harness>\n"),
              text.hasSuffix("\n</harness>") else {
            return blocks
        }
        let body = text.dropFirst("<harness>\n".count).dropLast("\n</harness>".count)
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty,
              lines.allSatisfy({
                  $0.hasPrefix("[info] ") || $0.hasPrefix("[warn] ") || $0.hasPrefix("[error] ")
              }) else {
            return blocks
        }
        var kept = Array(blocks.dropLast())
        let visibleNotes = lines.compactMap { line -> String? in
            if line.hasPrefix("[warn] ") { return String(line.dropFirst("[warn] ".count)) }
            if line.hasPrefix("[error] ") { return String(line.dropFirst("[error] ".count)) }
            return nil
        }.joined(separator: "\n")
        if visibleNotes.isEmpty { return kept }
        if var tail = kept.last?.objectValue,
           tail["type"]?.stringValue == "text",
           let existing = tail["text"]?.stringValue {
            let joined = existing.isEmpty ? visibleNotes : (existing.hasSuffix("\n") ? existing + visibleNotes : existing + "\n" + visibleNotes)
            tail["text"] = .string(joined)
            kept[kept.count - 1] = .object(tail)
            return kept
        }
        kept.append(.object(["type": .string("text"), "text": .string(visibleNotes)]))
        return kept
    }

    private static func recordCommittedToolCalls(
        from entry: ConversationEntryView,
        into cache: inout [String: CommittedToolCall]
    ) {
        for message in entry.model ?? [] {
            guard let object = message.objectValue,
                  object["role"]?.stringValue == "assistant",
                  let content = object["content"]?.arrayValue else { continue }
            for block in content {
                guard let block = block.objectValue,
                      block["type"]?.stringValue == "toolCall",
                      let id = block["id"]?.stringValue, !id.isEmpty,
                      let name = block["name"]?.stringValue, !name.isEmpty else { continue }
                let args = block["arguments"]?.objectValue ?? [:]
                cache[id] = CommittedToolCall(name: name, arguments: args)
            }
        }
    }

    private static func arguments(fromPartialJson raw: String?) -> [String: JSONValue]? {
        guard let raw, let data = raw.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return value.objectValue
    }

    private static func fingerprint(_ entry: ConversationEntryView) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(entry) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Tool renderers (matches server/src/mobile-renderer-segments.ts)

    private static func mergeToolCallView(
        existing: JSONValue?,
        segments: ConversationToolCallView
    ) -> JSONValue? {
        var view = existing.flatMap { Self.decode(ConversationToolCallView.self, from: $0) } ?? ConversationToolCallView()
        view.callSegments = segments.callSegments
        return Self.encodeToJSONValue(view)
    }

    private static func toolCallView(
        name: String,
        arguments: [String: JSONValue]
    ) -> ConversationToolCallView? {
        let rawPath = arguments["path"]?.stringValue ?? ""
        let path = shortenedPath(rawPath)
        switch name {
        case "write":
            return ConversationToolCallView(callSegments: [
                StyledSegment(text: "write ", style: .bold),
                StyledSegment(text: path.isEmpty ? "…" : path, style: .accent),
            ])
        case "edit":
            return ConversationToolCallView(callSegments: [
                StyledSegment(text: "edit ", style: .bold),
                StyledSegment(text: path.isEmpty ? "…" : path, style: .accent),
            ])
        case "read":
            var segments = [
                StyledSegment(text: "read ", style: .bold),
                StyledSegment(text: path.isEmpty ? "…" : path, style: .accent),
            ]
            let offset = arguments["offset"]?.numberValue.map { Int($0) }
            let limit = arguments["limit"]?.numberValue.map { Int($0) }
            if offset != nil || limit != nil {
                let start = offset ?? 1
                let end = limit.map { String(start + $0 - 1) } ?? ""
                segments.append(StyledSegment(text: ":\(start)\(end.isEmpty ? "" : "-\(end)")", style: .warning))
            }
            return ConversationToolCallView(callSegments: segments)
        case "ls":
            let displayPath = path.isEmpty ? "." : path
            return ConversationToolCallView(callSegments: [
                StyledSegment(text: "ls ", style: .bold),
                StyledSegment(text: displayPath, style: .accent),
            ])
        case "find":
            let pattern = arguments["pattern"]?.stringValue ?? ""
            let displayPath = path.isEmpty ? "." : path
            return ConversationToolCallView(callSegments: [
                StyledSegment(text: "find ", style: .bold),
                StyledSegment(text: pattern.isEmpty ? "*" : pattern, style: .accent),
                StyledSegment(text: " in \(displayPath)", style: .muted),
            ])
        case "grep":
            let pattern = arguments["pattern"]?.stringValue ?? ""
            let displayPath = path.isEmpty ? "." : path
            var segments = [
                StyledSegment(text: "grep ", style: .bold),
                StyledSegment(text: "/\(pattern)/", style: .accent),
                StyledSegment(text: " in \(displayPath)", style: .muted),
            ]
            if let glob = arguments["glob"]?.stringValue, !glob.isEmpty {
                segments.append(StyledSegment(text: " (\(glob))", style: .dim))
            }
            return ConversationToolCallView(callSegments: segments)
        default:
            return nil
        }
    }

    private static func toolResultSegments(
        name: String,
        details: [String: JSONValue]?,
        isError: Bool
    ) -> [StyledSegment] {
        guard !isError else { return [] }
        switch name {
        case "write":
            return [StyledSegment(text: "✓", style: .success)]
        case "edit":
            if let line = details?["firstChangedLine"]?.numberValue.map(Int.init) {
                return [StyledSegment(text: "applied :\(line)", style: .success)]
            }
            return [StyledSegment(text: "applied", style: .success)]
        default:
            return []
        }
    }

    private static func shortenedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        guard !home.isEmpty, path.hasPrefix(home) else { return path }
        return "~" + path.dropFirst(home.count)
    }

    // MARK: - Frame builders

    static func updateFrame(
        conversationId: Int,
        entries: [ConversationEntryView]?,
        docs: [String: JSONValue]?
    ) -> JSONValue {
        var frame: [String: JSONValue] = [
            "type": .string("update"),
            "conversationId": .number(Double(conversationId)),
        ]
        if let entries, !entries.isEmpty, let encoded = Self.encodeToJSONValue(entries) {
            frame["entries"] = encoded
        }
        if let docs, !docs.isEmpty {
            frame["docs"] = .object(docs)
        }
        return .object(frame)
    }

    static func snapshotFrame(
        conversationId: Int,
        head: Int = 0,
        entries: [ConversationEntryView],
        liveDoc: JSONValue,
        inboxDoc: JSONValue = .object(["steering": .array([]), "followUp": .array([])]),
        extensionUIDoc: JSONValue = extensionUIView(suggestions: []),
        hasOlder: Bool = false
    ) -> JSONValue {
        let projectedEntries = Self.projectEntries(entries)
        var committedCalls: [String: CommittedToolCall] = [:]
        for entry in projectedEntries {
            Self.recordCommittedToolCalls(from: entry, into: &committedCalls)
        }
        let encodedEntries = Self.encodeToJSONValue(projectedEntries) ?? .array([])
        let docs: [String: JSONValue] = [
            "pi.live": Self.projectLiveDoc(liveDoc, committedCalls: committedCalls),
            "pi.inbox": Self.projectInboxDoc(inboxDoc),
            Self.extensionUIDocKind: extensionUIDoc,
        ]
        return .object([
            "type": .string("snapshot"),
            "conversationId": .number(Double(conversationId)),
            "head": .number(Double(head)),
            "hasOlder": .bool(hasOlder),
            "entries": encodedEntries,
            "docs": .object(docs),
        ])
    }

    static func stateFrame(session: Session) -> JSONValue {
        let sessionValue = Self.encodeToJSONValue(session) ?? .object([:])
        return .object([
            "type": .string("state"),
            "session": sessionValue,
        ])
    }

    static func appSessionSummaryFrame(
        type: String = "session_summary",
        session: Session,
        emittedAt: Int64
    ) -> JSONValue {
        let summaryValue = Self.encodeToJSONValue(SessionSummary(from: session)) ?? .object([:])
        var frame: [String: JSONValue] = [
            "type": .string(type),
            "sessionId": .string(session.id),
            "emittedAt": .number(Double(emittedAt)),
            "summary": summaryValue,
        ]
        if let workspaceId = session.workspaceId {
            frame["workspaceId"] = .string(workspaceId)
        }
        return .object(frame)
    }

    static func encodeToJSONValue<T: Encodable>(_ value: T) -> JSONValue? {
        guard let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return nil
        }
        return decoded
    }

    private static func sessionWithLifecycle(
        _ base: Session,
        status: SessionStatus,
        lastActivity: Date,
        lastMessage: String?
    ) -> Session {
        Session(
            id: base.id,
            workspaceId: base.workspaceId,
            workspaceName: base.workspaceName,
            worktreeId: base.worktreeId,
            name: base.name,
            status: status,
            createdAt: base.createdAt,
            lastActivity: lastActivity,
            lastAgentReplyAt: base.lastAgentReplyAt,
            currentTurnStartedAt: base.currentTurnStartedAt,
            programStatus: base.programStatus,
            model: base.model,
            messageCount: base.messageCount,
            tokens: base.tokens,
            cost: base.cost,
            changeStats: base.changeStats,
            contextTokens: base.contextTokens,
            contextWindow: base.contextWindow,
            firstMessage: base.firstMessage,
            lastMessage: lastMessage ?? base.lastMessage,
            thinkingLevel: base.thinkingLevel,
            runtime: base.runtime,
            mirror: base.mirror,
            launch: base.launch,
            parentSessionId: base.parentSessionId,
            ephemeral: base.ephemeral,
            warnings: base.warnings,
            engine: base.engine
        )
    }

    private static func decode<T: Decodable>(_ type: T.Type, from value: JSONValue) -> T? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func parseJSONObject(_ json: String) -> [String: JSONValue] {
        guard let data = json.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              let object = value.objectValue else {
            return [:]
        }
        return object
    }

    private static func extractLastText(from entries: [ConversationEntryView]) -> String? {
        for entry in entries.reversed() {
            for message in (entry.model ?? []).reversed() {
                guard let obj = message.objectValue,
                      let role = obj["role"]?.stringValue,
                      role == "assistant" || role == "user",
                      let text = Self.extractText(fromContent: obj["content"]),
                      !text.isEmpty else { continue }
                return text
            }
        }
        return nil
    }

    private static func extractText(fromContent content: JSONValue?) -> String? {
        switch content {
        case .string(let text):
            return text
        case .array(let blocks):
            let texts = blocks.compactMap { block -> String? in
                guard let obj = block.objectValue,
                      obj["type"]?.stringValue == "text" else { return nil }
                return obj["text"]?.stringValue
            }
            return texts.isEmpty ? nil : texts.joined()
        default:
            return nil
        }
    }
}
