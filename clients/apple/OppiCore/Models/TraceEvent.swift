import Foundation

/// A single event from the full pi JSONL trace.
///
/// Returned by `GET /workspaces/:workspaceId/sessions/:id` (`trace` payload).
/// Contains the complete tool call history including tool calls and thinking.
struct TraceLifecycleEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case agentStart
        case agentEnd
        case agentSettled
        case turnStart
        case turnEnd
        case toolStart
        case toolEnd
    }

    let id: String
    let event: Kind
    let timestamp: String
    let turnIndex: Int?
    let toolCallId: String?
    let toolName: String?
    let isError: Bool?

    init(
        id: String,
        event: Kind,
        timestamp: String,
        turnIndex: Int? = nil,
        toolCallId: String? = nil,
        toolName: String? = nil,
        isError: Bool? = nil
    ) {
        self.id = id
        self.event = event
        self.timestamp = timestamp
        self.turnIndex = turnIndex
        self.toolCallId = toolCallId
        self.toolName = toolName
        self.isError = isError
    }
}

struct TraceEvent: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let type: TraceEventType
    let timestamp: String

    // Text content (user, assistant, system)
    let text: String?
    /// Stable identity within one projected assistant message. Optional so
    /// traces from older servers remain decodable.
    let contentIndex: Int?
    let runOrdinal: Int?

    // Tool call fields
    let tool: String?
    let args: [String: JSONValue]?
    let callSegments: [StyledSegment]?
    var outputPresentation: ToolOutputPresentation? = nil
    var outputAvailability: ToolOutputAvailability? = nil
    var inputPresentation: ToolInputPresentation? = nil
    var display: ToolDisplay? = nil
    var nestedCalls: NestedToolCalls? = nil
    /// The calls of a tool result that have a view (`McpAppRef`).
    var apps: [McpAppRef]? = nil

    // Tool result fields
    let output: String?
    let outputTruncated: Bool?
    let outputPreviewBytes: Int?
    let outputTotalBytes: Int?
    let toolCallId: String?
    let toolName: String?
    let isError: Bool?
    let resultSegments: [StyledSegment]?

    // Persisted lifecycle rides on original trace event types so older clients
    // safely ignore these fields instead of rejecting new enum discriminators.
    let lifecycleBefore: [TraceLifecycleEvent]?
    let lifecycleAfter: [TraceLifecycleEvent]?

    // Tool result details (expandedText, presentationFormat, etc.)
    var details: JSONValue? = nil

    // Thinking
    let thinking: String?

    // Optional semantic presentation for custom/system events.
    let presentation: TraceEventPresentation?

    /// User events only: another agent session sent this input.
    var origin: MessageOrigin? = nil
    /// User events only: the places from panes and the things the message carried; `text` is the typed text.
    var context: [PromptContextItem]? = nil
    ///
    /// User events only: images the server stores in the session attachment store. Their bytes
    /// are fetched from `/sessions/{id}/attachments/{attachmentId}`; `text` carries a data URI
    /// only for an image the server could not store.
    var media: [TraceMediaAttachment]? = nil

    /// System events only: this is a cache-miss notice, shown like the live `cache_miss` frame.
    /// Its `id` is that frame's id, so a row the live frame added updates in place.
    var cacheMiss: Bool? = nil

    init(
        id: String,
        type: TraceEventType,
        timestamp: String,
        text: String? = nil,
        contentIndex: Int? = nil,
        runOrdinal: Int? = nil,
        tool: String? = nil,
        args: [String: JSONValue]? = nil,
        callSegments: [StyledSegment]? = nil,
        output: String? = nil,
        outputTruncated: Bool? = nil,
        outputPreviewBytes: Int? = nil,
        outputTotalBytes: Int? = nil,
        toolCallId: String? = nil,
        toolName: String? = nil,
        isError: Bool? = nil,
        resultSegments: [StyledSegment]? = nil,
        lifecycleBefore: [TraceLifecycleEvent]? = nil,
        lifecycleAfter: [TraceLifecycleEvent]? = nil,
        details: JSONValue? = nil,
        thinking: String? = nil,
        presentation: TraceEventPresentation? = nil,
        outputPresentation: ToolOutputPresentation? = nil,
        outputAvailability: ToolOutputAvailability? = nil,
        inputPresentation: ToolInputPresentation? = nil,
        nestedCalls: NestedToolCalls? = nil,
        display: ToolDisplay? = nil,
        origin: MessageOrigin? = nil,
        context: [PromptContextItem]? = nil,
        media: [TraceMediaAttachment]? = nil,
        cacheMiss: Bool? = nil
    ) {
        self.id = id
        self.type = type
        self.timestamp = timestamp
        self.text = text
        self.contentIndex = contentIndex
        self.runOrdinal = runOrdinal
        self.tool = tool
        self.args = args
        self.callSegments = callSegments
        self.output = output
        self.outputTruncated = outputTruncated
        self.outputPreviewBytes = outputPreviewBytes
        self.outputTotalBytes = outputTotalBytes
        self.toolCallId = toolCallId
        self.toolName = toolName
        self.isError = isError
        self.resultSegments = resultSegments
        self.lifecycleBefore = lifecycleBefore
        self.lifecycleAfter = lifecycleAfter
        self.details = details
        self.thinking = thinking
        self.presentation = presentation
        self.outputPresentation = outputPresentation
        self.outputAvailability = outputAvailability
        self.inputPresentation = inputPresentation
        self.nestedCalls = nestedCalls
        self.display = display
        self.origin = origin
        self.context = context
        self.media = media
        self.cacheMiss = cacheMiss
    }
}

/// One image of a user message, the same shape as a tool `details.media[]` entry. Field names
/// match the server's attachment record.
///
/// An entry with an `id` is a stored attachment the client fetches. An entry without one is a
/// placeholder for an image the server could not store and left inline in the text; it is
/// listed only so a mixed message keeps content order.
struct TraceMediaAttachment: Codable, Equatable, Sendable {
    let kind: String
    let id: String?
    let mimeType: String
    /// The session that owns the stored bytes. A conversation can be bound to more than one
    /// session; the reference names the one whose attachment store holds the image.
    let sessionId: String?
    let fileName: String?
    let sizeBytes: Int?
    let sha256: String?
    let width: Int?
    let height: Int?
    let durationSeconds: Double?
    /// True on a placeholder: the image is inline in the event's text, not stored.
    let inline: Bool?

    init(
        kind: String,
        id: String? = nil,
        mimeType: String,
        sessionId: String? = nil,
        fileName: String? = nil,
        sizeBytes: Int? = nil,
        sha256: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        durationSeconds: Double? = nil,
        inline: Bool? = nil
    ) {
        self.kind = kind
        self.id = id
        self.mimeType = mimeType
        self.sessionId = sessionId
        self.fileName = fileName
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.width = width
        self.height = height
        self.durationSeconds = durationSeconds
        self.inline = inline
    }
}

/// Who sent a user-role input the user did not type: another agent session, a chat view, or a
/// plugin of the host.
struct MessageOrigin: Codable, Equatable, Sendable {
    /// `session` or `view`; the field leaves room for other agent senders.
    let kind: String
    let sessionId: String
    let name: String?
    /// `task` (handed over at spawn), `report` (a background child's answer),
    /// or `message` (session_send or a chat view). Unknown values still decode.
    let intent: String
    /// A report only: how the child's run ended, `done` or `failed`. Nil from an older
    /// server and on other intents; an unknown value still decodes.
    var outcome: String? = nil
    /// A view origin only: the calling view's id (e.g. `acme.work`), or the plugin's name.
    var view: String? = nil
    /// A plugin's message only: the plugin's title as the host knows it, whatever `name` says.
    var source: String? = nil
    /// With `source`: the sender's icon.
    var icon: IconChoice? = nil

    /// True when a view or a plugin sent the message rather than another session: no chat to open.
    var isView: Bool { kind == "view" }

    /// Whose plugin's message this is, where the sender's name does not say it already.
    var sourceTitle: String? { source == senderName ? nil : source }

    /// The outcome as a word for the chat's fold line: "Done", "Failed", or an unknown
    /// value as sent. Nil without an outcome.
    var outcomeTitle: String? {
        switch outcome {
        case nil: nil
        case "done": String(localized: "Done")
        case "failed": String(localized: "Failed")
        case let other?: other
        }
    }

    /// The fold line's mark: success for a finished report, error for a failed one.
    var outcomeAccent: String? {
        switch outcome {
        case "done": "success"
        case "failed": "error"
        default: nil
        }
    }

    /// The sender's display name, or a fallback when none is set.
    var senderName: String {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return isView ? String(localized: "a view") : String(localized: "another session")
        }
        return name
    }

    /// What the input is: a child's answer, the task handed over at spawn, or a
    /// message another session sent. An unknown intent still reads as a message.
    var intentTitle: String {
        switch intent {
        case "report": return String(localized: "Report")
        case "task": return String(localized: "Task")
        default: return String(localized: "Message")
        }
    }

    /// The open card's subtitle: what it is, and a report's outcome ("Report \u{00B7} Done"),
    /// or the plugin a message is from.
    var intentSubtitle: String {
        sourceTitle ?? [intentTitle, outcomeTitle].compactMap(\.self).joined(separator: " \u{00B7} ")
    }

    /// Row caption: what it is and who sent it, e.g. "Report from Review".
    var caption: String {
        String(localized: "\(intentTitle) from \(senderName)")
    }

    /// The caption with the plugin a message is from, as the Session Outline lists it and the
    /// card's header speaks it.
    var spokenCaption: String {
        [caption, sourceTitle].compactMap(\.self).joined(separator: ", ")
    }
}

struct TracePageMetadata: Codable, Equatable, Sendable {
    let hasOlder: Bool
    let olderCursor: String?
    let traceVersion: String
    let previewBytes: Int
    let staleCursor: Bool
}

struct TracePageMetrics: Codable, Equatable, Sendable {
    let rawEntryCount: Int
    let traceEventCount: Int
    let selectedRawEntryCount: Int
    let jsonlBytes: Int
    let scannedBytes: Int
    let readMs: Double
    let parseMs: Double
    let selectMs: Double
    let formatMs: Double
    let previewMs: Double
}

struct TraceEventPresentation: Codable, Equatable, Sendable {
    let kind: String
    let title: String
    let subtitle: String?
    let status: String?
    let body: String?
    let fields: [TraceEventPresentationField]?
    let accent: String?
    var output: Output? = nil
    /// Buttons the server offers on the card. Drawn by `kind` only, never by a card's
    /// or action's name; an older server sends none.
    var actions: [Action]? = nil
    /// What was answered, one for each question. Such a card is drawn as an answered question,
    /// without `body`, which says the same.
    var answers: [Answer]? = nil
    /// The thing the card was sent from, drawn as a card of its own in it.
    var thing: ThingCard? = nil

    var terminalOutput: Output? { output?.kind == "terminal" ? output : nil }

    /// The actions this app can run: `pickModel` opens the model picker and sends the
    /// choice with `run_card_action`; `reviewRequest` opens the page of the request its `id`
    /// names. A kind it does not know is left out.
    var runnableActions: [Action] { actions?.filter { [Action.pickModel, Action.reviewRequest].contains($0.kind) } ?? [] }

    struct Action: Codable, Equatable, Sendable {
        static let pickModel = "pickModel"
        static let reviewRequest = "reviewRequest"
        let id: String
        let title: String
        let kind: String
    }

    /// One answered question. Neither picks nor a remark: it was passed over.
    struct Answer: Codable, Equatable, Sendable {
        /// The question, where the card's title does not say it (one of several).
        var question: String?
        /// The labels picked.
        let picked: [String]
        /// The person's words: beside the picks, or alone as their answer.
        var remark: String?
        /// The file of the pick, when it is one.
        var file: ArtifactFile?
    }

    struct Output: Codable, Equatable, Sendable {
        let kind: String
        let entryId: String
        let command: String?
        let truncated: Bool?
    }
}

struct TraceEventPresentationField: Codable, Equatable, Sendable {
    let label: String
    let value: String
}

enum TraceEventType: String, Codable, Sendable {
    case user
    case assistant
    case toolCall
    case toolResult
    case thinking
    case system
    case compaction
}
