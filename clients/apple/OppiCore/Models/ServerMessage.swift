import Foundation

/// Messages received from the server over WebSocket.
///
/// Manual Decodable with `type` discriminator. Unknown types decode to
/// `.unknown` instead of throwing — future server additions remain non-fatal.
/// Server-provided STT backend metadata, sent with `dictation_ready`.
/// Used to tag client metrics with the actual provider/model the server is using.
struct DictationProviderInfo: Sendable, Equatable {
    let sttProvider: String
    let sttModel: String
}

struct DictationTranscriptSplit: Sendable, Equatable {
    let committedText: String?
    let activeText: String?
}

enum AudioPlaybackBehavior: String, Codable, Sendable, Equatable {
    case tapToPlay
    case playNow
}

struct AssistantMessageContentPart: Codable, Sendable, Equatable {
    let kind: String
    let content: String?
    let contentIndex: Int
    let toolCallId: String?
    let id: String?

    init(
        kind: String,
        content: String? = nil,
        contentIndex: Int,
        toolCallId: String? = nil,
        id: String? = nil
    ) {
        self.kind = kind
        self.content = content
        self.contentIndex = contentIndex
        self.toolCallId = toolCallId
        self.id = id
    }
}

enum VoiceCallLifecycleState: String, Codable, Sendable, Equatable {
    case active
    case ended
}

enum VoiceCallFrontendState: String, Codable, Sendable, Equatable {
    case attached
    case detached
}

enum VoiceCallDelegationState: String, Codable, Sendable, Equatable {
    case delegated
    case acknowledged
    case working
    case blocked
    case completed
}

enum VoiceCallDelegationUpdateKind: String, Codable, Sendable, Equatable {
    case delegated
    case progress
    case blocked
    case final
}

struct VoiceCallDelegationSnapshot: Codable, Sendable, Equatable {
    let delegationId: String
    let utteranceId: String
    let request: String
    let state: VoiceCallDelegationState
    let createdAt: Int64
    let latestText: String?
}

struct VoiceCallStateSnapshot: Codable, Sendable, Equatable {
    let callId: String
    let controlSessionId: String
    let lifecycle: VoiceCallLifecycleState
    let frontend: VoiceCallFrontendState
    let controllerLeaseEpoch: Int
    let controllerLeaseExpiresAt: Int64
    let eventSeq: Int
    let startedAt: Int64
    let updatedAt: Int64
    let delegations: [VoiceCallDelegationSnapshot]
    let partialTranscript: String?

    init(
        callId: String,
        controlSessionId: String,
        lifecycle: VoiceCallLifecycleState,
        frontend: VoiceCallFrontendState,
        controllerLeaseEpoch: Int,
        controllerLeaseExpiresAt: Int64,
        eventSeq: Int,
        startedAt: Int64,
        updatedAt: Int64,
        delegations: [VoiceCallDelegationSnapshot],
        partialTranscript: String? = nil
    ) {
        self.callId = callId
        self.controlSessionId = controlSessionId
        self.lifecycle = lifecycle
        self.frontend = frontend
        self.controllerLeaseEpoch = controllerLeaseEpoch
        self.controllerLeaseExpiresAt = controllerLeaseExpiresAt
        self.eventSeq = eventSeq
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.delegations = delegations
        self.partialTranscript = partialTranscript
    }
}

struct VoiceDelegationUpdateMessage: Sendable, Equatable {
    let callId: String
    let controlSessionId: String
    let eventSeq: Int
    let delegationId: String
    let utteranceId: String
    let kind: VoiceCallDelegationUpdateKind
    let text: String
    let createdAt: Int64
}

struct AudioStreamMessage: Sendable, Equatable {
    enum StreamEvent: String, Codable, Sendable {
        case metadata
        case chunk
        case done
        case error
    }

    let id: String
    let event: StreamEvent
    let mimeType: String
    let sampleRate: Int?
    let channels: Int?
    let chunkIndex: Int?
    let audioBase64: String?
    let text: String?
    let durationSeconds: Double?
    let playbackBehavior: AudioPlaybackBehavior?
}

/// One problem or warning in a pane layout document (`docs/layouts.md`).
struct LayoutIssue: Codable, Sendable, Equatable {
    let code: String
    let path: String
    let message: String
}

/// A layout file as the server read it. `state` is `valid`, `invalid`, `newer`, or `missing`; the
/// document stays JSON here, and the typed leaves are read where a layout opens.
struct LayoutFileState: Codable, Sendable, Equatable {
    let state: String
    var hash: String?
    var layout: JSONValue?
    var warnings: [LayoutIssue]?
    var problems: [LayoutIssue]?
    /// The file's version when it is newer than the server reads.
    var v: Int?
    var title: String?
}

/// A layouts file a session's tracked `write` or `edit` left (`layout_proposal`). Sent only to a
/// client that declares `pane-layouts:v1`.
struct LayoutProposal: Codable, Sendable, Equatable {
    let toolCallId: String
    let workspaceId: String
    let worktreeId: String
    let checkout: String
    let name: String
    let path: String
    let file: LayoutFileState
    /// The file no longer holds what this tool call left.
    var changed: Bool?
}

enum ServerMessage: Sendable, Equatable {
    // Connection lifecycle
    case streamConnected(userName: String, serverDictationAvailable: Bool)
    case connected(session: Session)
    case state(session: Session)
    case sessionSummary(SessionSummary)
    case sessionEnded(reason: String)
    case sessionDeleted(sessionId: String)
    case stopRequested(source: StopLifecycleSource, reason: String?)
    case stopConfirmed(source: StopLifecycleSource, reason: String?)
    case stopFailed(source: StopLifecycleSource, reason: String)

    // Agent streaming
    case agentStart
    case agentEnd
    case agentSettled
    case messageEnd(
        role: String,
        content: String,
        assistantContent: [AssistantMessageContentPart]? = nil,
        entryId: String? = nil,
        /// User role only: another agent session sent this input.
        origin: MessageOrigin? = nil,
        /// User role only: places from panes the message carried; `content` is the typed text.
        context: [PromptContextItem]? = nil
    )
    case cacheMiss(id: String, message: String)
    case notice(id: String, message: String)
    case customCard(id: String, text: String, presentation: TraceEventPresentation)
    case textDelta(delta: String, contentIndex: Int? = nil)
    case thinkingDelta(delta: String, contentIndex: Int? = nil)
    case audioStream(AudioStreamMessage)

    // Tool execution
    case toolStart(tool: String, args: [String: JSONValue], toolCallId: String?, callSegments: [StyledSegment]?, inputPresentation: ToolInputPresentation? = nil, display: ToolDisplay? = nil, outputPresentation: ToolOutputPresentation? = nil, parentToolCallId: String? = nil)
    case toolUpdate(tool: String, args: [String: JSONValue], toolCallId: String?, callSegments: [StyledSegment]?, inputPresentation: ToolInputPresentation? = nil, display: ToolDisplay? = nil, outputPresentation: ToolOutputPresentation? = nil, parentToolCallId: String? = nil)
    case toolOutput(output: String, isError: Bool, toolCallId: String?, mode: ToolOutputMode, truncated: Bool, totalBytes: Int?, details: JSONValue?, outputAvailability: ToolOutputAvailability? = nil, parentToolCallId: String? = nil)
    case toolEnd(tool: String, toolCallId: String?, details: JSONValue?, isError: Bool, resultSegments: [StyledSegment]?, nestedCalls: NestedToolCalls? = nil, outputPresentation: ToolOutputPresentation? = nil, outputAvailability: ToolOutputAvailability? = nil, parentToolCallId: String? = nil)

    // Message queue
    case queueState(queue: MessageQueueState)
    case queueItemStarted(kind: MessageQueueKind, item: MessageQueueItem, queueVersion: Int)

    // Turn delivery acknowledgements
    case turnAck(command: String, clientTurnId: String, stage: TurnAckStage, requestId: String?, duplicate: Bool)

    // Command responses (from forwarded commands). On a failure the app can act on, `code` is
    // its stable name (`TurnRefusalNotice`); `error` is the runtime's text.
    case commandResult(command: String, requestId: String?, success: Bool, data: JSONValue?, error: String?, code: String? = nil)

    // Compaction
    case compactionStart(reason: String)
    case compactionEnd(aborted: Bool, willRetry: Bool, summary: String?, tokensBefore: Int?, errorMessage: String? = nil)

    // Retry
    case retryStart(attempt: Int, maxAttempts: Int, delayMs: Int, errorMessage: String)
    case retryEnd(success: Bool, attempt: Int, finalError: String?)

    // Extension UI
    case extensionUIRequest(ExtensionUIRequest)
    case extensionUINotification(ExtensionUINotification)
    case extensionUISettled(id: String, sessionId: String)
    /// A composable surface: publish or replace by id. Present only for clients that advertise
    /// `extension-native-ui:v2:composites`; everyone else gets the v1 widget projection.
    case extensionUISurface(surface: ExtensionUISurface, sessionId: String?)
    /// A change to a surface already held, keyed by its id; `removed` means the surface is gone.
    case extensionUIPatch(patch: ExtensionUISurfacePatch)
    /// Every composable surface the server just handed this client whole, after its subscribe
    /// replay or a declaration: any other surface the client holds was removed while it was away.
    case extensionUILiveSurfaces(surfaceIds: [String], sessionId: String?)

    // Git status (workspace/worktree-level, pushed after file-mutating tool calls)
    case gitStatus(workspaceId: String, worktreeId: String?, status: GitStatus)

    // Pane layouts
    case layoutProposal(LayoutProposal)

    // Continuous voice control
    case voiceCallState(VoiceCallStateSnapshot)
    case voiceDelegationUpdate(VoiceDelegationUpdateMessage)

    // Dictation (session audio stream)
    case dictationReady(provider: DictationProviderInfo?, contextApplied: Bool? = nil)
    case dictationResult(text: String, snap: Bool, split: DictationTranscriptSplit? = nil)
    /// `incomplete`: the text may miss part of the take (the server kept its best text).
    case dictationFinal(text: String, split: DictationTranscriptSplit? = nil, incomplete: Bool = false)
    case dictationError(error: String, fatal: Bool)

    // Errors
    case error(message: String, code: String?, fatal: Bool)

    /// Durable conversation stream frame (`snapshot`, `update`, `older`) after `attach`.
    /// The frames carry no `sessionId`: the focused socket is bound to one session.
    case conversationStream(ConversationStreamServerMessage)

    /// The answer to this socket's `auth_renew`. The stream client consumes it; it never
    /// reaches session routing.
    case authRenewResult(StreamAuthRenewResult)

    // Unknown server message types are skipped, not fatal.
    case unknown(type: String)
}

// MARK: - Tool Output Mode

/// Transport mode for tool output: append (default delta) or replace (bounded tail preview).
enum ToolOutputMode: String, Codable, Sendable {
    case append
    case replace
}

// MARK: - Extension UI Request

struct ExtensionUIRequest: Sendable, Equatable, Identifiable {
    let id: String
    let sessionId: String
    let method: String
    var title: String?
    var options: [String]?
    var message: String?
    var placeholder: String?
    var prefill: String?
    var timeout: Int?
    var timeoutAt: Date?
    var workspaceId: String?
    var extensionScopeId: String?
    var extensionDisplayName: String?
    // Ask extension fields (method: "ask")
    var askQuestions: [AskQuestion]?
    var allowCustom: Bool?
    /// A `confirm`'s address to open (an MCP server's URL-mode question): shown whole with its
    /// host named, and opened in a browser the app cannot read.
    var url: String?

    init(
        id: String,
        sessionId: String,
        method: String,
        title: String? = nil,
        options: [String]? = nil,
        message: String? = nil,
        placeholder: String? = nil,
        prefill: String? = nil,
        timeout: Int? = nil,
        timeoutAt: Date? = nil,
        workspaceId: String? = nil,
        extensionScopeId: String? = nil,
        extensionDisplayName: String? = nil,
        askQuestions: [AskQuestion]? = nil,
        allowCustom: Bool? = nil,
        url: String? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.method = method
        self.title = title
        self.options = options
        self.message = message
        self.placeholder = placeholder
        self.prefill = prefill
        self.timeout = timeout
        self.timeoutAt = timeoutAt
        self.workspaceId = workspaceId
        self.extensionScopeId = extensionScopeId
        self.extensionDisplayName = extensionDisplayName
        self.askQuestions = askQuestions
        self.allowCustom = allowCustom
        self.url = url
    }
}

struct ExtensionUINotification: Sendable, Equatable {
    let method: String
    let message: String?
    let notifyType: String?
    let statusKey: String?
    let statusText: String?
    let title: String?
    let text: String?
    let widgetKey: String?
    let widgetLines: [String]?
    let widgetPlacement: String?
    let extensionScopeId: String?
    let extensionDisplayName: String?
    var workingIndicator: ExtensionUIWorkingIndicator? = nil
    var workingVisible: Bool? = nil
    var hiddenThinkingLabel: String? = nil
    var toolsExpanded: Bool? = nil
    var nativeSurface: ExtensionUINativeSurface? = nil

    init(
        method: String,
        message: String?,
        notifyType: String?,
        statusKey: String?,
        statusText: String?,
        title: String?,
        text: String?,
        widgetKey: String?,
        widgetLines: [String]?,
        widgetPlacement: String?,
        extensionScopeId: String? = nil,
        extensionDisplayName: String? = nil,
        workingIndicator: ExtensionUIWorkingIndicator? = nil,
        workingVisible: Bool? = nil,
        hiddenThinkingLabel: String? = nil,
        toolsExpanded: Bool? = nil,
        nativeSurface: ExtensionUINativeSurface? = nil
    ) {
        self.method = method
        self.message = message
        self.notifyType = notifyType
        self.statusKey = statusKey
        self.statusText = statusText
        self.title = title
        self.text = text
        self.widgetKey = widgetKey
        self.widgetLines = widgetLines
        self.widgetPlacement = widgetPlacement
        self.extensionScopeId = extensionScopeId
        self.extensionDisplayName = extensionDisplayName
        self.workingIndicator = workingIndicator
        self.workingVisible = workingVisible
        self.hiddenThinkingLabel = hiddenThinkingLabel
        self.toolsExpanded = toolsExpanded
        self.nativeSurface = nativeSurface
    }
}

struct ExtensionUIWorkingIndicator: Sendable, Equatable, Decodable {
    let frames: [String]?
    let intervalMs: Int?
}

enum TurnAckStage: String, Codable, Sendable {
    case accepted
    case dispatched
    case started

    var rank: Int {
        switch self {
        case .accepted: return 1
        case .dispatched: return 2
        case .started: return 3
        }
    }
}

enum StopLifecycleSource: String, Codable, Sendable {
    case user
    case timeout
    case server
}

// MARK: - Manual Decodable

extension ServerMessage: Decodable {
    enum CodingKeys: String, CodingKey {
        case type
        // stream_connected
        case userName, serverDictationAvailable
        // connected / state / session projection
        case session
        // session_ended / stop lifecycle
        case reason, source
        // message_end / cache_miss / notice / text_delta / thinking_delta / audio_stream
        case role, content, assistantContent, entryId, origin, context, delta, contentIndex, event, mimeType, sampleRate, channels, chunkIndex, audioBase64, durationSeconds, playbackBehavior, presentation
        // tool_start / tool_update / tool_end
        case tool, args, toolCallId, parentToolCallId, details, callSegments, resultSegments, inputPresentation, nestedCalls, display, outputPresentation, outputAvailability
        // tool_output
        case output, isError, mode, truncated, totalBytes
        // turn_ack
        case stage, clientTurnId, duplicate
        // error
        case error, code, fatal
        // extension_ui_settled; extension UI requests and notifications decode through their own types
        case id, sessionId
        // extension_ui_surface (a composable surface); extension_ui_patch decodes through its own type
        case surface
        // extension_ui_live_surfaces
        case surfaceIds
        case message
        // command_result
        case command, requestId, success, data
        // message queue
        case queue, kind, item, queueVersion
        // compaction
        case aborted, willRetry, summary, tokensBefore
        // retry
        case attempt, maxAttempts, delayMs, errorMessage, finalError
        // git_status
        case workspaceId, worktreeId, status
        // continuous voice control
        case callId, controlSessionId, lifecycle, frontend
        case controllerLeaseEpoch, controllerLeaseExpiresAt, eventSeq, startedAt, updatedAt
        case delegations, delegationId, utteranceId, createdAt, latestText
        case partialTranscript
        // dictation
        case sttProvider, sttModel, contextApplied
        case text, snap, committedText, activeText, incomplete
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)

        switch type {
        case "stream_connected":
            let userName = try c.decode(String.self, forKey: .userName)
            let serverDictationAvailable = try c.decode(Bool.self, forKey: .serverDictationAvailable)
            self = .streamConnected(userName: userName, serverDictationAvailable: serverDictationAvailable)

        case "connected":
            let session = try c.decode(Session.self, forKey: .session)
            self = .connected(session: session)

        case "state":
            let session = try c.decode(Session.self, forKey: .session)
            self = .state(session: session)

        case "session_summary":
            let summary = try c.decode(SessionSummary.self, forKey: .summary)
            self = .sessionSummary(summary)

        case "session_ended":
            let reason = try c.decode(String.self, forKey: .reason)
            self = .sessionEnded(reason: reason)

        case "session_deleted":
            let sid = try c.decode(String.self, forKey: .sessionId)
            self = .sessionDeleted(sessionId: sid)

        case "stop_requested":
            let source = try c.decode(StopLifecycleSource.self, forKey: .source)
            let reason = try c.decodeIfPresent(String.self, forKey: .reason)
            self = .stopRequested(source: source, reason: reason)

        case "stop_confirmed":
            let source = try c.decode(StopLifecycleSource.self, forKey: .source)
            let reason = try c.decodeIfPresent(String.self, forKey: .reason)
            self = .stopConfirmed(source: source, reason: reason)

        case "stop_failed":
            let source = try c.decode(StopLifecycleSource.self, forKey: .source)
            let reason = try c.decode(String.self, forKey: .reason)
            self = .stopFailed(source: source, reason: reason)

        case "agent_start":
            self = .agentStart

        case "agent_end":
            self = .agentEnd

        case "agent_settled":
            self = .agentSettled

        case "message_end":
            let role = try c.decode(String.self, forKey: .role)
            let content = try c.decode(String.self, forKey: .content)
            self = .messageEnd(
                role: role,
                content: content,
                assistantContent: try c.decodeIfPresent(
                    [AssistantMessageContentPart].self,
                    forKey: .assistantContent
                ),
                entryId: try c.decodeIfPresent(String.self, forKey: .entryId),
                origin: try c.decodeIfPresent(MessageOrigin.self, forKey: .origin),
                context: try c.decodeIfPresent([PromptContextItem].self, forKey: .context)
            )

        case "cache_miss":
            self = .cacheMiss(
                id: try c.decode(String.self, forKey: .id),
                message: try c.decode(String.self, forKey: .message)
            )

        case "notice":
            self = .notice(
                id: try c.decode(String.self, forKey: .id),
                message: try c.decode(String.self, forKey: .message)
            )

        case "custom_card":
            self = .customCard(
                id: try c.decode(String.self, forKey: .id),
                text: try c.decode(String.self, forKey: .text),
                presentation: try c.decode(TraceEventPresentation.self, forKey: .presentation)
            )

        case "text_delta":
            let delta = try c.decode(String.self, forKey: .delta)
            self = .textDelta(
                delta: delta,
                contentIndex: try c.decodeIfPresent(Int.self, forKey: .contentIndex)
            )

        case "thinking_delta":
            let delta = try c.decode(String.self, forKey: .delta)
            let contentIndex = try c.decodeIfPresent(Int.self, forKey: .contentIndex)
            self = .thinkingDelta(delta: delta, contentIndex: contentIndex)

        case "audio_stream":
            let stream = AudioStreamMessage(
                id: try c.decode(String.self, forKey: .id),
                event: try c.decode(AudioStreamMessage.StreamEvent.self, forKey: .event),
                mimeType: try c.decode(String.self, forKey: .mimeType),
                sampleRate: try c.decodeIfPresent(Int.self, forKey: .sampleRate),
                channels: try c.decodeIfPresent(Int.self, forKey: .channels),
                chunkIndex: try c.decodeIfPresent(Int.self, forKey: .chunkIndex),
                audioBase64: try c.decodeIfPresent(String.self, forKey: .audioBase64),
                text: try c.decodeIfPresent(String.self, forKey: .text),
                durationSeconds: try c.decodeIfPresent(Double.self, forKey: .durationSeconds),
                playbackBehavior: try c.decodeIfPresent(AudioPlaybackBehavior.self, forKey: .playbackBehavior)
            )
            self = .audioStream(stream)

        case "tool_start":
            let tool = try c.decode(String.self, forKey: .tool)
            let args = try c.decodeIfPresent([String: JSONValue].self, forKey: .args) ?? [:]
            let tcId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
            let callSegs = try c.decodeIfPresent([StyledSegment].self, forKey: .callSegments)
            self = .toolStart(tool: tool, args: args, toolCallId: tcId, callSegments: callSegs,
                              inputPresentation: try c.decodeIfPresent(ToolInputPresentation.self, forKey: .inputPresentation),
                              display: try c.decodeIfPresent(ToolDisplay.self, forKey: .display),
                              outputPresentation: try c.decodeIfPresent(ToolOutputPresentation.self, forKey: .outputPresentation),
                              parentToolCallId: try? c.decodeIfPresent(String.self, forKey: .parentToolCallId))

        case "tool_update":
            let tool = try c.decode(String.self, forKey: .tool)
            let args = try c.decodeIfPresent([String: JSONValue].self, forKey: .args) ?? [:]
            let tcId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
            let callSegs = try c.decodeIfPresent([StyledSegment].self, forKey: .callSegments)
            self = .toolUpdate(tool: tool, args: args, toolCallId: tcId, callSegments: callSegs,
                               inputPresentation: try c.decodeIfPresent(ToolInputPresentation.self, forKey: .inputPresentation),
                               display: try c.decodeIfPresent(ToolDisplay.self, forKey: .display),
                               outputPresentation: try c.decodeIfPresent(ToolOutputPresentation.self, forKey: .outputPresentation),
                               parentToolCallId: try? c.decodeIfPresent(String.self, forKey: .parentToolCallId))

        case "tool_output":
            let output = try c.decode(String.self, forKey: .output)
            let isErr = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
            let tcId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
            let mode = try c.decodeIfPresent(ToolOutputMode.self, forKey: .mode) ?? .append
            let truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
            let totalBytes = try c.decodeIfPresent(Int.self, forKey: .totalBytes)
            let details = try c.decodeIfPresent(JSONValue.self, forKey: .details)
            self = .toolOutput(output: output, isError: isErr, toolCallId: tcId, mode: mode, truncated: truncated, totalBytes: totalBytes, details: details,
                               outputAvailability: try c.decodeIfPresent(ToolOutputAvailability.self, forKey: .outputAvailability),
                               parentToolCallId: try? c.decodeIfPresent(String.self, forKey: .parentToolCallId))

        case "tool_end":
            let tool = try c.decode(String.self, forKey: .tool)
            let tcId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
            let details = try c.decodeIfPresent(JSONValue.self, forKey: .details)
            let isError = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
            let resultSegs = try c.decodeIfPresent([StyledSegment].self, forKey: .resultSegments)
            self = .toolEnd(tool: tool, toolCallId: tcId, details: details, isError: isError, resultSegments: resultSegs,
                            nestedCalls: try c.decodeIfPresent(NestedToolCalls.self, forKey: .nestedCalls),
                            outputPresentation: try c.decodeIfPresent(ToolOutputPresentation.self, forKey: .outputPresentation),
                            outputAvailability: try c.decodeIfPresent(ToolOutputAvailability.self, forKey: .outputAvailability),
                            parentToolCallId: try? c.decodeIfPresent(String.self, forKey: .parentToolCallId))

        case "queue_state":
            let queue = try c.decode(MessageQueueState.self, forKey: .queue)
            self = .queueState(queue: queue)

        case "queue_item_started":
            let kind = try c.decode(MessageQueueKind.self, forKey: .kind)
            let item = try c.decode(MessageQueueItem.self, forKey: .item)
            let queueVersion = try c.decode(Int.self, forKey: .queueVersion)
            self = .queueItemStarted(kind: kind, item: item, queueVersion: queueVersion)

        case "turn_ack":
            let command = try c.decode(String.self, forKey: .command)
            let clientTurnId = try c.decode(String.self, forKey: .clientTurnId)
            let stage = try c.decode(TurnAckStage.self, forKey: .stage)
            let requestId = try c.decodeIfPresent(String.self, forKey: .requestId)
            let duplicate = try c.decodeIfPresent(Bool.self, forKey: .duplicate) ?? false
            self = .turnAck(
                command: command,
                clientTurnId: clientTurnId,
                stage: stage,
                requestId: requestId,
                duplicate: duplicate
            )

        case "command_result":
            let cmd = try c.decode(String.self, forKey: .command)
            let reqId = try c.decodeIfPresent(String.self, forKey: .requestId)
            let success = try c.decode(Bool.self, forKey: .success)
            let data = try c.decodeIfPresent(JSONValue.self, forKey: .data)
            let error = try c.decodeIfPresent(String.self, forKey: .error)
            let code = try c.decodeIfPresent(String.self, forKey: .code)
            self = .commandResult(command: cmd, requestId: reqId, success: success, data: data, error: error, code: code)

        case "compaction_start":
            let reason = try c.decode(String.self, forKey: .reason)
            self = .compactionStart(reason: reason)

        case "compaction_end":
            let aborted = try c.decodeIfPresent(Bool.self, forKey: .aborted) ?? false
            let willRetry = try c.decodeIfPresent(Bool.self, forKey: .willRetry) ?? false
            let summary = try c.decodeIfPresent(String.self, forKey: .summary)
            let tokensBefore = try c.decodeIfPresent(Int.self, forKey: .tokensBefore)
            let errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
            self = .compactionEnd(
                aborted: aborted,
                willRetry: willRetry,
                summary: summary,
                tokensBefore: tokensBefore,
                errorMessage: errorMessage
            )

        case "retry_start":
            let attempt = try c.decode(Int.self, forKey: .attempt)
            let maxAttempts = try c.decode(Int.self, forKey: .maxAttempts)
            let delayMs = try c.decode(Int.self, forKey: .delayMs)
            let errorMessage = try c.decode(String.self, forKey: .errorMessage)
            self = .retryStart(attempt: attempt, maxAttempts: maxAttempts, delayMs: delayMs, errorMessage: errorMessage)

        case "retry_end":
            let success = try c.decode(Bool.self, forKey: .success)
            let attempt = try c.decode(Int.self, forKey: .attempt)
            let finalError = try c.decodeIfPresent(String.self, forKey: .finalError)
            self = .retryEnd(success: success, attempt: attempt, finalError: finalError)

        case "error":
            let msg = try c.decode(String.self, forKey: .error)
            let code = try c.decodeIfPresent(String.self, forKey: .code)
            let fatal = try c.decodeIfPresent(Bool.self, forKey: .fatal) ?? false
            self = .error(message: msg, code: code, fatal: fatal)

        case "extension_ui_request":
            // Same wire shape as the app-event stream; one decoder for both.
            self = .extensionUIRequest(try ExtensionUIRequest(from: decoder))

        case "extension_ui_settled":
            let id = try c.decode(String.self, forKey: .id)
            let sessionId = try c.decode(String.self, forKey: .sessionId)
            self = .extensionUISettled(id: id, sessionId: sessionId)

        case "extension_ui_notification":
            self = .extensionUINotification(try ExtensionUINotification(from: decoder))

        case "extension_ui_surface":
            self = .extensionUISurface(
                surface: try c.decode(ExtensionUISurface.self, forKey: .surface),
                sessionId: try c.decodeIfPresent(String.self, forKey: .sessionId)
            )

        case "extension_ui_patch":
            self = .extensionUIPatch(patch: try ExtensionUISurfacePatch(from: decoder))

        case "extension_ui_live_surfaces":
            self = .extensionUILiveSurfaces(
                surfaceIds: try c.decode([String].self, forKey: .surfaceIds),
                sessionId: try c.decodeIfPresent(String.self, forKey: .sessionId)
            )

        case "git_status":
            let workspaceId = try c.decode(String.self, forKey: .workspaceId)
            let worktreeId = try c.decodeIfPresent(String.self, forKey: .worktreeId)
            let status = try c.decode(GitStatus.self, forKey: .status)
            self = .gitStatus(workspaceId: workspaceId, worktreeId: worktreeId, status: status)

        case "layout_proposal":
            self = .layoutProposal(try LayoutProposal(from: decoder))

        // ── Continuous voice control ──
        case "voice_call_state":
            self = .voiceCallState(
                VoiceCallStateSnapshot(
                    callId: try c.decode(String.self, forKey: .callId),
                    controlSessionId: try c.decode(String.self, forKey: .controlSessionId),
                    lifecycle: try c.decode(VoiceCallLifecycleState.self, forKey: .lifecycle),
                    frontend: try c.decode(VoiceCallFrontendState.self, forKey: .frontend),
                    controllerLeaseEpoch: try c.decode(Int.self, forKey: .controllerLeaseEpoch),
                    controllerLeaseExpiresAt: try c.decode(Int64.self, forKey: .controllerLeaseExpiresAt),
                    eventSeq: try c.decode(Int.self, forKey: .eventSeq),
                    startedAt: try c.decode(Int64.self, forKey: .startedAt),
                    updatedAt: try c.decode(Int64.self, forKey: .updatedAt),
                    delegations: try c.decode([VoiceCallDelegationSnapshot].self, forKey: .delegations),
                    partialTranscript: try c.decodeIfPresent(String.self, forKey: .partialTranscript)
                )
            )

        case "voice_delegation_update":
            self = .voiceDelegationUpdate(
                VoiceDelegationUpdateMessage(
                    callId: try c.decode(String.self, forKey: .callId),
                    controlSessionId: try c.decode(String.self, forKey: .controlSessionId),
                    eventSeq: try c.decode(Int.self, forKey: .eventSeq),
                    delegationId: try c.decode(String.self, forKey: .delegationId),
                    utteranceId: try c.decode(String.self, forKey: .utteranceId),
                    kind: try c.decode(VoiceCallDelegationUpdateKind.self, forKey: .kind),
                    text: try c.decode(String.self, forKey: .text),
                    createdAt: try c.decode(Int64.self, forKey: .createdAt)
                )
            )

        // ── Dictation ──
        case "dictation_ready":
            let providerName = try c.decodeIfPresent(String.self, forKey: .sttProvider)
            let model = try c.decodeIfPresent(String.self, forKey: .sttModel)
            let contextApplied = try c.decodeIfPresent(Bool.self, forKey: .contextApplied)
            let info: DictationProviderInfo?
            if let providerName, let model {
                info = DictationProviderInfo(
                    sttProvider: providerName,
                    sttModel: model
                )
            } else {
                info = nil
            }
            self = .dictationReady(provider: info, contextApplied: contextApplied)

        case "dictation_result":
            let text = try c.decode(String.self, forKey: .text)
            let snap = try c.decodeIfPresent(Bool.self, forKey: .snap) ?? false
            let split = DictationTranscriptSplit(
                committedText: try c.decodeIfPresent(String.self, forKey: .committedText),
                activeText: try c.decodeIfPresent(String.self, forKey: .activeText)
            )
            self = .dictationResult(
                text: text,
                snap: snap,
                split: split.committedText == nil && split.activeText == nil ? nil : split
            )

        case "dictation_final":
            let text = try c.decode(String.self, forKey: .text)
            let split = DictationTranscriptSplit(
                committedText: try c.decodeIfPresent(String.self, forKey: .committedText),
                activeText: try c.decodeIfPresent(String.self, forKey: .activeText)
            )
            self = .dictationFinal(
                text: text,
                split: split.committedText == nil && split.activeText == nil ? nil : split,
                incomplete: try c.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false
            )

        case "dictation_error":
            let errorMsg = try c.decode(String.self, forKey: .error)
            let fatal = try c.decodeIfPresent(Bool.self, forKey: .fatal) ?? false
            self = .dictationError(error: errorMsg, fatal: fatal)

        case "snapshot", "update", "older":
            self = .conversationStream(try ConversationStreamServerMessage(from: decoder))

        case "auth_renew_result":
            self = .authRenewResult(try StreamAuthRenewResult(from: decoder))

        default:
            self = .unknown(type: type)
        }
    }
}

// MARK: - Stream Message Wrapper

/// Wraps a `ServerMessage` with stream routing metadata.
///
/// Split session streams bind the session in the URL, and the server may still
/// emit `sessionId` so the client can use the same decoder and router.
struct StreamMessage: Sendable, Equatable {
    let sessionId: String?
    let seq: Int?
    let currentSeq: Int?
    let runtimeEpoch: String?
    let message: ServerMessage

    init(
        sessionId: String?,
        seq: Int?,
        currentSeq: Int?,
        runtimeEpoch: String? = nil,
        message: ServerMessage
    ) {
        self.sessionId = sessionId
        self.seq = seq
        self.currentSeq = currentSeq
        self.runtimeEpoch = runtimeEpoch
        self.message = message
    }
}

/// Transport metadata attached to the same frame as a server message.
struct InboundStreamMeta: Sendable, Equatable {
    let seq: Int?
    let currentSeq: Int?
    let runtimeEpoch: String?
    let receivedAtMs: Int64?
    let transportPath: ConnectionTransportPath

    init(
        seq: Int?,
        currentSeq: Int?,
        runtimeEpoch: String? = nil,
        receivedAtMs: Int64? = nil,
        transportPath: ConnectionTransportPath = .paired
    ) {
        self.seq = seq
        self.currentSeq = currentSeq
        self.runtimeEpoch = runtimeEpoch
        self.receivedAtMs = receivedAtMs
        self.transportPath = transportPath
    }
}

/// A decoded JSON WebSocket stream frame with its metadata kept in-band.
struct StreamFrameEvent: Sendable, Equatable {
    let sessionId: String?
    let message: ServerMessage
    let meta: InboundStreamMeta?
}

/// A session-routed stream event. Chat session consumers receive this instead
/// of reconstructing metadata from a side queue.
struct SessionStreamEvent: Sendable, Equatable {
    let sessionId: String
    let message: ServerMessage
    let meta: InboundStreamMeta?
}

extension StreamMessage: Decodable {
    enum CodingKeys: String, CodingKey {
        case sessionId, seq, currentSeq, runtimeEpoch
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        seq = try c.decodeIfPresent(Int.self, forKey: .seq)
        currentSeq = try c.decodeIfPresent(Int.self, forKey: .currentSeq)
        runtimeEpoch = try c.decodeIfPresent(String.self, forKey: .runtimeEpoch)
        message = try ServerMessage(from: decoder)
    }

    static func decode(from text: String) throws -> StreamMessage {
        guard let data = text.data(using: .utf8) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "Invalid UTF-8 in WebSocket message")
            )
        }
        return try JSONDecoder().decode(StreamMessage.self, from: data)
    }
}

// MARK: - Decode from raw WebSocket data

extension ServerMessage {
    var typeLabel: String {
        switch self {
        case .streamConnected: "streamConnected"
        case .connected: "connected"
        case .state: "state"
        case .sessionSummary: "sessionSummary"
        case .sessionEnded: "sessionEnded"
        case .sessionDeleted: "sessionDeleted"
        case .stopRequested: "stopRequested"
        case .stopConfirmed: "stopConfirmed"
        case .stopFailed: "stopFailed"
        case .agentStart: "agentStart"
        case .agentEnd: "agentEnd"
        case .agentSettled: "agentSettled"
        case .messageEnd: "messageEnd"
        case .cacheMiss: "cacheMiss"
        case .notice: "notice"
        case .customCard: "customCard"
        case .textDelta: "textDelta"
        case .thinkingDelta: "thinkingDelta"
        case .audioStream: "audioStream"
        case .toolStart: "toolStart"
        case .toolUpdate: "toolUpdate"
        case .toolOutput: "toolOutput"
        case .toolEnd: "toolEnd"
        case .queueState: "queueState"
        case .queueItemStarted: "queueItemStarted"
        case .turnAck: "turnAck"
        case .commandResult: "commandResult"
        case .compactionStart: "compactionStart"
        case .compactionEnd: "compactionEnd"
        case .retryStart: "retryStart"
        case .retryEnd: "retryEnd"
        case .extensionUIRequest: "extensionUIRequest"
        case .extensionUINotification: "extensionUINotification"
        case .extensionUISettled: "extensionUISettled"
        case .extensionUISurface: "extensionUISurface"
        case .extensionUIPatch: "extensionUIPatch"
        case .extensionUILiveSurfaces: "extensionUILiveSurfaces"
        case .gitStatus: "gitStatus"
        case .layoutProposal: "layoutProposal"
        case .voiceCallState: "voiceCallState"
        case .voiceDelegationUpdate: "voiceDelegationUpdate"
        case .dictationReady: "dictationReady"
        case .dictationResult: "dictationResult"
        case .dictationFinal: "dictationFinal"
        case .dictationError: "dictationError"
        case .error: "error"
        case .conversationStream: "conversationStream"
        case .authRenewResult: "authRenewResult"
        case .unknown(let type): "unknown(\(type))"
        }
    }

    // periphery:ignore - used by OppiTests via @testable import
    /// Decode a `ServerMessage` from raw WebSocket text data.
    static func decode(from text: String) throws -> ServerMessage {
        guard let data = text.data(using: .utf8) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "Invalid UTF-8 in WebSocket message")
            )
        }
        return try JSONDecoder().decode(ServerMessage.self, from: data)
    }
}
