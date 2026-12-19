import CryptoKit
import Foundation

/// iOS calendar access as phone tools need it: write-only access adds events but reads none.
enum PhoneCalendarAuthorization: Equatable, Sendable {
    case notDetermined
    /// Refused, or restricted on this device.
    case denied
    case writeOnly
    case full
}

/// One calendar, as `calendar_list` returns it.
struct PhoneCalendarInfo: Equatable, Sendable {
    let id: String
    let title: String
    /// The account: "iCloud", an Exchange address, "On My iPhone".
    let source: String
    /// `#RRGGBB`.
    let color: String
    let writable: Bool
    let isDefault: Bool
}

/// One event occurrence. Its id is `<calendar item id>@<start, Unix seconds>`, the same for every read of that
/// occurrence and for the event `calendar_create_event` returns.
struct PhoneCalendarEvent: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let start: Date
    /// For an all-day event, the midnight after its last day.
    let end: Date
    let allDay: Bool
    let location: String?
    let notes: String?
    let calendarId: String
    let calendarTitle: String
}

/// What `calendar_create_event` adds, validated.
struct PhoneEventDraft: Equatable, Sendable {
    var title: String
    var start: Date
    var end: Date
    var allDay: Bool
    var location: String?
    var notes: String?
    /// Nil: the default calendar.
    var calendarId: String?
}

/// This device's calendar as phone tools read and write it. `EventKitCalendarStore` is the device's own
/// (`DeviceCalendar.swift`); tests supply a store in memory.
@MainActor
protocol PhoneCalendarStore: AnyObject {
    var authorization: PhoneCalendarAuthorization { get }
    /// Asks iOS for full access once; the answer is read back from `authorization`.
    func requestFullAccess() async
    func phoneCalendars() -> [PhoneCalendarInfo]
    /// Events overlapping `interval`, in every calendar or only `calendarIds`, without cancelled ones.
    func phoneEvents(in interval: DateInterval, calendarIds: Set<String>?) -> [PhoneCalendarEvent]
    /// Saves the event; throws `PhoneCalendarError` for a calendar that is missing or read-only.
    func createEvent(_ draft: PhoneEventDraft) throws -> PhoneCalendarEvent
}

enum PhoneCalendarError: Error, Equatable {
    case unknownCalendar(String)
    case readOnlyCalendar(String)
    case noDefaultCalendar
    case saveFailed(String)

    var message: String {
        switch self {
        case .unknownCalendar(let id): "No calendar has id \(id). Call calendar_list for the ids."
        case .readOnlyCalendar(let title): "The calendar \(title) is read-only. Choose a writable calendar from calendar_list."
        case .noDefaultCalendar: "This phone has no default calendar for new events. Pass calendarId."
        case .saveFailed(let reason): "The event could not be saved: \(reason)"
        }
    }
}

// MARK: - Dates

/// ISO 8601 as phone tools read and write it: out with the device's offset; in with an offset, `Z`, local time
/// without one, or a bare date (local midnight).
enum PhoneToolDates {
    static func format(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// The date, and whether the text was a bare date.
    static func parse(_ text: String, timeZone: TimeZone = .current) -> (date: Date, dateOnly: Bool)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            if let date = formatter.date(from: trimmed) { return (date, false) }
        }
        for (format, dateOnly) in [("yyyy-MM-dd'T'HH:mm:ss", false), ("yyyy-MM-dd'T'HH:mm", false), ("yyyy-MM-dd", true)] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return (date, dateOnly) }
        }
        return nil
    }
}

// MARK: - Arguments

/// A tool's arguments failed validation: `invalid_args` with this message.
struct PhoneToolArgumentError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// `calendar_events`' arguments, validated, with the page it asks for.
struct PhoneCalendarQuery: Equatable, Sendable {
    static let defaultLimit = 100
    static let maxLimit = 500
    /// The longest range one call reads.
    static let maxRangeDays = 366

    let interval: DateInterval
    /// Nil: every calendar.
    let calendarIds: [String]?
    let limit: Int
    let offset: Int

    init(_ arguments: [String: JSONValue]) throws(PhoneToolArgumentError) {
        try PhoneToolArguments.rejectUnknown(arguments, allowed: ["start", "end", "calendarIds", "limit", "cursor"])
        let start = try PhoneToolArguments.date(arguments, "start").date
        let end = try PhoneToolArguments.date(arguments, "end").date
        guard end > start else { throw PhoneToolArgumentError("end must be after start.") }
        guard end.timeIntervalSince(start) <= Double(Self.maxRangeDays) * 86_400 else {
            throw PhoneToolArgumentError("The range may span at most \(Self.maxRangeDays) days; split it into several calls.")
        }
        interval = DateInterval(start: start, end: end)
        switch arguments["calendarIds"] {
        case nil, .null?: calendarIds = nil
        case .array(let values)?:
            let ids = values.compactMap(\.stringValue)
            guard ids.count == values.count, !ids.isEmpty else {
                throw PhoneToolArgumentError("calendarIds must be a non-empty array of calendar ids.")
            }
            calendarIds = Array(Set(ids)).sorted()
        default: throw PhoneToolArgumentError("calendarIds must be an array of calendar ids.")
        }
        switch arguments["limit"] {
        case nil, .null?: limit = Self.defaultLimit
        case .number(let value)? where value.rounded() == value && value >= 1 && value <= Double(Self.maxLimit):
            limit = Int(value)
        default: throw PhoneToolArgumentError("limit must be a whole number from 1 to \(Self.maxLimit).")
        }
        switch arguments["cursor"] {
        case nil, .null?: offset = 0
        case .string(let cursor)?:
            guard let page = Self.decodeCursor(cursor), page.query == Self.queryKey(interval, calendarIds) else {
                throw PhoneToolArgumentError("cursor does not belong to this query: pass the same start, end and calendarIds as the call that returned it.")
            }
            offset = page.offset
        default: throw PhoneToolArgumentError("cursor must be the nextCursor string of the previous page.")
        }
    }

    /// The cursor of the page after `offset + count` events.
    func cursor(after count: Int) -> String {
        let payload = "v1|\(offset + count)|\(Self.queryKey(interval, calendarIds))"
        return Data(payload.utf8).base64EncodedString()
    }

    private static func queryKey(_ interval: DateInterval, _ calendarIds: [String]?) -> String {
        let text = "\(interval.start.timeIntervalSince1970)|\(interval.end.timeIntervalSince1970)|\(calendarIds?.joined(separator: ",") ?? "*")"
        return SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func decodeCursor(_ cursor: String) -> (offset: Int, query: String)? {
        guard let data = Data(base64Encoded: cursor) else { return nil }
        let parts = String(decoding: data, as: UTF8.self).split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "v1", let offset = Int(parts[1]), offset >= 0 else { return nil }
        return (offset, String(parts[2]))
    }
}

/// `calendar_create_event`'s arguments, validated.
struct PhoneCreateEventRequest: Equatable, Sendable {
    let draft: PhoneEventDraft
    let idempotencyKey: String?

    init(_ arguments: [String: JSONValue], calendar: Calendar = .current) throws(PhoneToolArgumentError) {
        try PhoneToolArguments.rejectUnknown(
            arguments,
            allowed: ["title", "start", "end", "allDay", "location", "notes", "calendarId", "idempotencyKey"]
        )
        let title = try PhoneToolArguments.string(arguments, "title")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { throw PhoneToolArgumentError("title is required.") }
        let allDay: Bool
        switch arguments["allDay"] {
        case nil, .null?: allDay = false
        case .bool(let value)?: allDay = value
        default: throw PhoneToolArgumentError("allDay must be true or false.")
        }
        let start = try PhoneToolArguments.date(arguments, "start")
        let end = try PhoneToolArguments.date(arguments, "end")
        guard end.date >= start.date else { throw PhoneToolArgumentError("end must not be before start.") }
        var startDate = start.date
        var endDate = end.date
        if allDay {
            // Whole days: from the start's midnight to the midnight after the last day. An end at a later midnight
            // is already exclusive; a bare date or any other time names the last day.
            startDate = calendar.startOfDay(for: start.date)
            let endDay = calendar.startOfDay(for: end.date)
            let endIsMidnight = endDay == end.date && !end.dateOnly
            endDate = endIsMidnight && endDay > startDate ? endDay : calendar.date(byAdding: .day, value: 1, to: endDay) ?? endDay
        }
        draft = PhoneEventDraft(
            title: title,
            start: startDate,
            end: endDate,
            allDay: allDay,
            location: try PhoneToolArguments.string(arguments, "location").flatMap(Self.nonBlank),
            notes: try PhoneToolArguments.string(arguments, "notes").flatMap(Self.nonBlank),
            calendarId: try PhoneToolArguments.string(arguments, "calendarId").flatMap(Self.nonBlank)
        )
        idempotencyKey = try PhoneToolArguments.string(arguments, "idempotencyKey").flatMap(Self.nonBlank)
    }

    /// What a repeat with the same idempotency key must match: every field of the draft.
    var fingerprint: String {
        let fields = [
            draft.title, "\(draft.start.timeIntervalSince1970)", "\(draft.end.timeIntervalSince1970)", "\(draft.allDay)",
            draft.location ?? "", draft.notes ?? "", draft.calendarId ?? "",
        ]
        return SHA256.hash(data: Data(fields.joined(separator: "\u{1F}").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func nonBlank(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
}

enum PhoneToolArguments {
    static func rejectUnknown(_ arguments: [String: JSONValue], allowed: Set<String>) throws(PhoneToolArgumentError) {
        let unknown = arguments.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty else {
            throw PhoneToolArgumentError("Unknown argument \(unknown.joined(separator: ", ")). Allowed: \(allowed.sorted().joined(separator: ", ")).")
        }
    }

    static func string(_ arguments: [String: JSONValue], _ key: String) throws(PhoneToolArgumentError) -> String? {
        switch arguments[key] {
        case nil, .null?: return nil
        case .string(let value)?: return value
        default: throw PhoneToolArgumentError("\(key) must be a string.")
        }
    }

    static func date(_ arguments: [String: JSONValue], _ key: String) throws(PhoneToolArgumentError) -> (date: Date, dateOnly: Bool) {
        guard let text = try string(arguments, key) else { throw PhoneToolArgumentError("\(key) is required.") }
        guard let parsed = PhoneToolDates.parse(text) else {
            throw PhoneToolArgumentError("\(key) is not an ISO 8601 date: \(text). Use 2026-12-18T09:00:00-08:00 or 2026-12-18.")
        }
        return parsed
    }
}

// MARK: - Structured values

extension PhoneCalendarInfo {
    var json: JSONValue {
        .object([
            "id": .string(id), "title": .string(title), "source": .string(source), "color": .string(color),
            "writable": .bool(writable), "isDefault": .bool(isDefault),
        ])
    }
}

extension PhoneCalendarEvent {
    var json: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id),
            "title": .string(title),
            "start": .string(PhoneToolDates.format(start)),
            "end": .string(PhoneToolDates.format(end)),
            "allDay": .bool(allDay),
            "calendar": .object(["id": .string(calendarId), "title": .string(calendarTitle)]),
        ]
        if let location { object["location"] = .string(location) }
        if let notes { object["notes"] = .string(notes) }
        return .object(object)
    }

    /// `<calendar item id>@<start, Unix seconds>`.
    static func occurrenceId(itemId: String, start: Date) -> String {
        "\(itemId)@\(Int(start.timeIntervalSince1970.rounded(.down)))"
    }
}
