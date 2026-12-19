import Foundation

/// Phone tools: tools this app implements in Swift for agents, offered to This iPhone's sessions as ordinary tools
/// (`PhoneToolsService.hostTools`) and to a paired server's sessions as the built-in MCP server `phone`. Each tool
/// has this one definition, which both callers read: name, description, input and output JSON Schemas, and MCP
/// annotations. Every call runs through `PhoneToolsService`, which asks the owner first.
enum PhoneTool: String, CaseIterable, Sendable, Codable {
    case calendarList = "calendar_list"
    case calendarEvents = "calendar_events"
    case calendarCreateEvent = "calendar_create_event"

    var name: String { rawValue }

    /// The tool in lowerCamelCase, for accessibility ids (`calendarEvents`).
    var key: String {
        switch self {
        case .calendarList: "calendarList"
        case .calendarEvents: "calendarEvents"
        case .calendarCreateEvent: "calendarCreateEvent"
        }
    }

    /// Writes something on the device: Allow Once is the sheet's primary answer. Scripts may call it; its
    /// idempotency key keeps a retried or replayed script from adding twice.
    var isWrite: Bool { self == .calendarCreateEvent }

    /// The SF Symbol for what the tool does, on top of its approval sheet (`ToolIcon` draws it). A server names the
    /// same symbol in the call's `ToolDisplay.icon` (`server/src/mobile-renderer-display.ts`, `PHONE_TOOL_ICONS`);
    /// `PhoneToolsWireTests` checks both against `protocol/phone-tools.json`.
    var symbol: String {
        switch self {
        case .calendarList, .calendarEvents: "calendar"
        case .calendarCreateEvent: "calendar.badge.plus"
        }
    }

    /// The tool's job in a few words, for the remembered-approvals list.
    var title: String {
        switch self {
        case .calendarList: String(localized: "List calendars")
        case .calendarEvents: String(localized: "Read calendar events")
        case .calendarCreateEvent: String(localized: "Add calendar events")
        }
    }

    var description: String {
        switch self {
        case .calendarList:
            """
            List the calendars on the user's phone: id, title, account, color, whether events can be added, and the default one. The owner approves the call on the phone. Failures carry error.code: not_approved, permission_denied, invalid_args, phone_offline.
            """
        case .calendarEvents:
            """
            Read events on the user's phone overlapping start to end (ISO 8601, at most 366 days), oldest first. Returns up to limit events (default 100) and nextCursor when more remain. Event ids are stable and match calendar_create_event's. The owner approves the call on the phone; failures carry error.code.
            """
        case .calendarCreateEvent:
            """
            Add one event to the user's calendar on their phone; the owner approves each call there. Pass an idempotencyKey so a retry returns the first event (duplicate: true) instead of adding another. Returns the event, with the id calendar_events uses. Failures carry error.code.
            """
        }
    }

    /// MCP annotations; `readOnlyHint` also marks the tools scripts may call without changing anything.
    var annotations: Annotations {
        switch self {
        case .calendarList, .calendarEvents:
            Annotations(readOnly: true, destructive: false, idempotent: true)
        case .calendarCreateEvent:
            // A repeat without an idempotency key adds a second event.
            Annotations(readOnly: false, destructive: false, idempotent: false)
        }
    }

    struct Annotations: Equatable, Sendable {
        var readOnly: Bool
        var destructive: Bool
        var idempotent: Bool
        /// The phone's own calendar, not the open world.
        var openWorld = false
    }

    var inputSchema: JSONValue {
        switch self {
        case .calendarList:
            .object(["type": "object", "properties": .object([:]), "additionalProperties": false])
        case .calendarEvents:
            .object([
                "type": "object",
                "properties": .object([
                    "start": Self.string("Start of the range, ISO 8601: 2026-12-18T00:00:00-08:00, local time without an offset, or a date for local midnight."),
                    "end": Self.string("End of the range, ISO 8601, after start and at most 366 days later."),
                    "calendarIds": .object([
                        "type": "array",
                        "items": .object(["type": "string"]),
                        "description": "Only these calendars (ids from calendar_list). Default: every calendar.",
                    ]),
                    "limit": .object([
                        "type": "integer", "minimum": 1, "maximum": .number(Double(PhoneCalendarQuery.maxLimit)),
                        "description": "Events per page. Default 100, at most 500.",
                    ]),
                    "cursor": Self.string("nextCursor from the previous page; pass the same start, end and calendarIds."),
                ]),
                "required": ["start", "end"],
                "additionalProperties": false,
            ])
        case .calendarCreateEvent:
            .object([
                "type": "object",
                "properties": .object([
                    "title": Self.string("The event's title."),
                    "start": Self.string("Start, ISO 8601 with an offset (or local time without one); a date for an all-day event."),
                    "end": Self.string("End, ISO 8601; not before start. For an all-day event, the last day (inclusive) or the next midnight."),
                    "allDay": .object(["type": "boolean", "description": "An all-day event. Default false."]),
                    "location": Self.string("Where it happens."),
                    "notes": Self.string("Notes on the event."),
                    "calendarId": Self.string("Calendar id from calendar_list. Default: the phone's default calendar."),
                    "idempotencyKey": Self.string("A unique string for this event: a repeat with the same key returns the first event (duplicate: true) instead of adding another; the same key with other fields fails with invalid_args. Kept 30 days."),
                ]),
                "required": ["title", "start", "end"],
                "additionalProperties": false,
            ])
        }
    }

    /// What `structuredContent` holds. Every result may instead carry `error` (`{ code, message }`), so no field is
    /// required at the top.
    var outputSchema: JSONValue {
        let properties: [String: JSONValue] = switch self {
        case .calendarList:
            ["calendars": .object(["type": "array", "items": Self.calendarSchema])]
        case .calendarEvents:
            [
                "events": .object(["type": "array", "items": Self.eventSchema]),
                "nextCursor": Self.string("Present when more events remain: pass it as cursor."),
            ]
        case .calendarCreateEvent:
            [
                "event": Self.eventSchema,
                "duplicate": .object(["type": "boolean", "description": "True when an earlier call with this idempotencyKey added the event."]),
            ]
        }
        return .object([
            "type": "object",
            "properties": .object(properties.merging(["error": Self.errorSchema]) { first, _ in first }),
        ])
    }

    private static func string(_ description: String) -> JSONValue {
        .object(["type": "string", "description": .string(description)])
    }

    private static let calendarSchema: JSONValue = .object([
        "type": "object",
        "properties": .object([
            "id": .object(["type": "string"]),
            "title": .object(["type": "string"]),
            "source": .object(["type": "string", "description": "The account: iCloud, an Exchange address, On My iPhone."]),
            "color": .object(["type": "string", "description": "#RRGGBB"]),
            "writable": .object(["type": "boolean"]),
            "isDefault": .object(["type": "boolean", "description": "The default calendar for new events."]),
        ]),
        "required": ["id", "title", "source", "color", "writable", "isDefault"],
    ])

    private static let eventSchema: JSONValue = .object([
        "type": "object",
        "properties": .object([
            "id": .object(["type": "string", "description": "Stable for this occurrence."]),
            "title": .object(["type": "string"]),
            "start": .object(["type": "string", "description": "ISO 8601 with the offset."]),
            "end": .object(["type": "string", "description": "ISO 8601 with the offset."]),
            "allDay": .object(["type": "boolean"]),
            "location": .object(["type": "string"]),
            "notes": .object(["type": "string"]),
            "calendar": .object([
                "type": "object",
                "properties": .object(["id": .object(["type": "string"]), "title": .object(["type": "string"])]),
                "required": ["id", "title"],
            ]),
        ]),
        "required": ["id", "title", "start", "end", "allDay", "calendar"],
    ])

    static let errorSchema: JSONValue = .object([
        "type": "object",
        "description": "Set instead of the result when the call failed.",
        "properties": .object([
            "code": .object([
                "type": "string",
                "enum": .array(PhoneToolErrorCode.allCases.map { .string($0.rawValue) }),
            ]),
            "message": .object(["type": "string"]),
        ]),
        "required": ["code", "message"],
    ])
}

/// Why a call failed, as `structuredContent.error.code`. The server's relay adds `timeout` and its own
/// `phone_offline` in the same shape.
enum PhoneToolErrorCode: String, CaseIterable, Sendable {
    /// The owner denied it, did not answer in time, or Oppi went to the background.
    case notApproved = "not_approved"
    /// iOS calendar access is off, or write-only for a read.
    case permissionDenied = "permission_denied"
    case invalidArgs = "invalid_args"
    /// The app cannot ask now: it is not open on screen.
    case phoneOffline = "phone_offline"
    case timeout
}

/// One call's answer: a short text for the model and the typed value for programs. An error carries
/// `{ error: { code, message } }` and the message as text.
struct PhoneToolResult: Equatable, Sendable {
    var text: String
    var structured: JSONValue
    var isError: Bool

    static func success(_ text: String, _ structured: JSONValue) -> Self {
        Self(text: text, structured: structured, isError: false)
    }

    static func failure(_ code: PhoneToolErrorCode, _ message: String) -> Self {
        Self(
            text: message,
            structured: .object(["error": .object(["code": .string(code.rawValue), "message": .string(message)])]),
            isError: true
        )
    }

    var errorCode: PhoneToolErrorCode? {
        structured.objectValue?["error"]?.objectValue?["code"]?.stringValue.flatMap(PhoneToolErrorCode.init(rawValue:))
    }

    var structuredJSON: String { PhoneToolJSON.encode(structured) }
}

enum PhoneToolJSON {
    static func encode(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    static func decode(_ text: String) -> JSONValue? {
        try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }
}
