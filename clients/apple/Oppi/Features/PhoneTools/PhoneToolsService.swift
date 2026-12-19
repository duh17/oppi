import Foundation
import OSLog
import PiDeviceKit
import UIKit

private let serviceLogger = Logger(subsystem: AppIdentifiers.subsystem, category: "PhoneTools")

/// Runs phone tool calls for both callers (This iPhone's sessions and a paired server's), in one order:
///
/// 1. The Phone Tools experiment is on, the arguments are valid (`invalid_args`), and a repeated create with the
///    same idempotency key returns its first event at once; one whose key is still being created waits for that call
///    and then does the same. Keys are This iPhone's own, or one paired server's.
/// 2. Oppi is open on screen (`phone_offline`): only someone looking at the phone can approve.
/// 3. The owner approves on the sheet (`PhoneToolsApprovals`) unless they chose Always Allow for this tool and
///    this kind of caller (`not_approved` on deny, expiry, or background).
/// 4. iOS calendar access, asked for here the first time (`permission_denied` when off, or write-only for a read).
/// 5. The tool runs against the device's calendar, unless the caller gave up meanwhile (`not_approved`): a server
///    cancels a call it already reported as failed, so a cancelled create never adds the event.
@MainActor
final class PhoneToolsService {
    struct Environment {
        /// The Phone Tools experiment is on and this device offers it.
        var isEnabled: @MainActor () -> Bool
        /// Oppi is in front and active.
        var isActive: @MainActor () -> Bool
        /// "iPhone" or "iPad", for the messages a caller reads.
        var deviceKind: String
    }

    static let shared = PhoneToolsService(
        calendar: EventKitCalendarStore(),
        approvals: .shared,
        grants: PhoneToolsGrantStore(directory: PhoneToolsStorage.appDefault()),
        idempotency: PhoneToolsIdempotencyStore(directory: PhoneToolsStorage.appDefault()),
        environment: .live
    )

    let calendar: any PhoneCalendarStore
    let approvals: PhoneToolsApprovals
    let grants: PhoneToolsGrantStore
    private let idempotency: PhoneToolsIdempotencyStore
    private let environment: Environment
    /// Creates running under an idempotency key (`PhoneToolsIdempotencyStore.scoped`), with the calls waiting for each.
    private var creating: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(
        calendar: any PhoneCalendarStore,
        approvals: PhoneToolsApprovals,
        grants: PhoneToolsGrantStore,
        idempotency: PhoneToolsIdempotencyStore,
        environment: Environment
    ) {
        self.calendar = calendar
        self.approvals = approvals
        self.grants = grants
        self.idempotency = idempotency
        self.environment = environment
    }

    var isEnabled: Bool { environment.isEnabled() }

    /// The text iOS calendar access that is off asks the owner to change.
    static let accessOffMessage = String(localized: "Calendar access is off for Oppi. Turn it on in Settings › Apps › Oppi › Calendars.")
    static let writeOnlyMessage = String(localized: "Oppi can add events but not read your calendar. Allow Full Access in Settings › Apps › Oppi › Calendars.")

    /// A page of events stops before its encoded events pass this, well under the 256 KiB a server reads.
    static let pageByteBudget = 192 * 1024

    private enum Plan {
        case list
        case events(PhoneCalendarQuery)
        case create(PhoneCreateEventRequest)
    }

    // MARK: - Calls

    func call(_ name: String, argumentsJSON: String, caller: PhoneToolCaller) async -> PhoneToolResult {
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let arguments = trimmed.isEmpty ? .object([:]) : PhoneToolJSON.decode(trimmed) else {
            return .failure(.invalidArgs, "The arguments are not JSON.")
        }
        return await call(name, arguments: arguments, caller: caller)
    }

    func call(_ name: String, arguments: JSONValue, caller: PhoneToolCaller) async -> PhoneToolResult {
        guard let tool = PhoneTool(rawValue: name) else {
            return .failure(.invalidArgs, "No phone tool is named \(name).")
        }
        guard environment.isEnabled() else {
            return .failure(.notApproved, "Phone tools are off on this \(environment.deviceKind). Turn them on in Oppi's Settings › Experiments.")
        }
        guard case .object(let object) = arguments else {
            return .failure(.invalidArgs, "The arguments must be a JSON object.")
        }
        let plan: Plan
        do throws(PhoneToolArgumentError) {
            switch tool {
            case .calendarList:
                try PhoneToolArguments.rejectUnknown(object, allowed: [])
                plan = .list
            case .calendarEvents: plan = .events(try PhoneCalendarQuery(object))
            case .calendarCreateEvent: plan = .create(try PhoneCreateEventRequest(object))
            }
        } catch {
            return .failure(.invalidArgs, error.message)
        }
        guard case .create(let request) = plan, let key = request.idempotencyKey else {
            return await run(tool, plan, caller: caller)
        }
        let slot = PhoneToolsIdempotencyStore.scoped(key, caller.idempotencyScope)
        // A call with this key is still running: wait for it, then read what it left.
        while creating[slot] != nil {
            await withCheckedContinuation { creating[slot, default: []].append($0) }
        }
        switch idempotency.lookup(key: key, scope: caller.idempotencyScope, fingerprint: request.fingerprint) {
        case .new: break
        case .duplicate(let event): return Self.created(event, duplicate: true)
        case .conflict:
            return .failure(.invalidArgs, "idempotencyKey \(key) was already used for an event with other fields. Use a new key for a new event.")
        }
        creating[slot] = []
        defer {
            for waiter in creating.removeValue(forKey: slot) ?? [] { waiter.resume() }
        }
        return await run(tool, plan, caller: caller)
    }

    private func run(_ tool: PhoneTool, _ plan: Plan, caller: PhoneToolCaller) async -> PhoneToolResult {
        guard environment.isActive() else {
            return .failure(.phoneOffline, "Open Oppi on the \(environment.deviceKind) and try again.")
        }
        if !grants.allows(tool, for: caller.kind) {
            let request = PhoneToolsApprovalRequest(
                id: UUID(),
                tool: tool,
                caller: caller,
                details: details(of: plan),
                expiresAt: approvals.deadline()
            )
            switch await approvals.ask(request) {
            case .allowed(let always):
                if always { grants.allowAlways(tool, for: caller.kind) }
            case .denied:
                return .failure(.notApproved, "Denied on the \(environment.deviceKind).")
            case .expired:
                return .failure(.notApproved, "Not answered on the \(environment.deviceKind).")
            case .background:
                return .failure(.notApproved, "Oppi went to the background.")
            case .cancelled:
                return .failure(.notApproved, "The call was cancelled before it was answered.")
            }
        }
        if calendar.authorization == .notDetermined {
            await calendar.requestFullAccess()
        }
        switch (calendar.authorization, tool.isWrite) {
        case (.full, _), (.writeOnly, true): break
        case (.writeOnly, false): return .failure(.permissionDenied, Self.writeOnlyMessage)
        case (.denied, _), (.notDetermined, _): return .failure(.permissionDenied, Self.accessOffMessage)
        }
        // The iOS access alert makes the scene inactive, and the caller may have given up while it showed.
        guard !Task.isCancelled else {
            return .failure(.notApproved, "The call was cancelled before it ran.")
        }
        serviceLogger.info("Phone tool \(tool.name, privacy: .public) runs for \(caller.kind.rawValue, privacy: .public)")
        switch plan {
        case .list: return list()
        case .events(let query): return events(query)
        case .create(let request): return create(request, scope: caller.idempotencyScope)
        }
    }

    // MARK: - Tools

    private func list() -> PhoneToolResult {
        let calendars = calendar.phoneCalendars()
        let value: JSONValue = .object(["calendars": .array(calendars.map(\.json))])
        return .success("\(calendars.count) calendar\(calendars.count == 1 ? "" : "s").", value)
    }

    private func events(_ query: PhoneCalendarQuery) -> PhoneToolResult {
        var ids: Set<String>?
        if let requested = query.calendarIds {
            let known = Set(calendar.phoneCalendars().map(\.id))
            if let unknown = requested.first(where: { !known.contains($0) }) {
                return .failure(.invalidArgs, PhoneCalendarError.unknownCalendar(unknown).message)
            }
            ids = Set(requested)
        }
        let all = calendar.phoneEvents(in: query.interval, calendarIds: ids)
            .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        // Up to `limit` events, fewer once their encoded size reaches the budget; always at least one.
        var page: [JSONValue] = []
        var bytes = 0
        for event in all.dropFirst(query.offset).prefix(query.limit) {
            let json = event.json
            let size = PhoneToolJSON.encode(json).utf8.count + 1
            if !page.isEmpty, bytes + size > Self.pageByteBudget { break }
            bytes += size
            page.append(json)
        }
        var value: [String: JSONValue] = ["events": .array(page)]
        let remaining = max(0, all.count - query.offset - page.count)
        if remaining > 0 { value["nextCursor"] = .string(query.cursor(after: page.count)) }
        let range = "\(PhoneToolDates.format(query.interval.start)) to \(PhoneToolDates.format(query.interval.end))"
        var summary = "\(page.count) event\(page.count == 1 ? "" : "s") from \(range)"
        if remaining > 0 { summary += "; \(remaining) more, pass nextCursor as cursor" }
        return .success("\(summary).", .object(value))
    }

    private func create(_ request: PhoneCreateEventRequest, scope: String) -> PhoneToolResult {
        let event: PhoneCalendarEvent
        do {
            event = try calendar.createEvent(request.draft)
        } catch let error as PhoneCalendarError {
            return .failure(.invalidArgs, error.message)
        } catch {
            return .failure(.invalidArgs, error.localizedDescription)
        }
        if let key = request.idempotencyKey {
            idempotency.remember(key: key, scope: scope, fingerprint: request.fingerprint, event: event)
        }
        return Self.created(event, duplicate: false)
    }

    private static func created(_ event: PhoneCalendarEvent, duplicate: Bool) -> PhoneToolResult {
        let value: JSONValue = .object(["event": event.json, "duplicate": .bool(duplicate)])
        let verb = duplicate ? "Already added" : "Added"
        return .success("\(verb) \"\(event.title)\" to \(event.calendarTitle).", value)
    }

    // MARK: - What the sheet shows

    private func details(of plan: Plan) -> [PhoneToolsApprovalDetail] {
        switch plan {
        case .list:
            return [PhoneToolsApprovalDetail(
                key: "reads",
                label: String(localized: "Reads"),
                value: String(localized: "Each calendar's name, account, and color, and whether events can be added to it")
            )]
        case .events(let query):
            let calendars = query.calendarIds.map { ids in
                ids.map { id in calendarTitle(id) ?? id }.joined(separator: ", ")
            } ?? String(localized: "All calendars")
            return [
                PhoneToolsApprovalDetail(key: "from", label: String(localized: "From"), value: Self.display(query.interval.start, allDay: false)),
                PhoneToolsApprovalDetail(key: "to", label: String(localized: "To"), value: Self.display(query.interval.end, allDay: false)),
                PhoneToolsApprovalDetail(key: "calendars", label: String(localized: "Calendars"), value: calendars),
                PhoneToolsApprovalDetail(
                    key: "reads",
                    label: String(localized: "Reads"),
                    value: String(localized: "Up to \(query.limit) events: title, time, location, notes, and calendar")
                ),
            ]
        case .create(let request):
            let draft = request.draft
            let lastDay = draft.allDay ? draft.end.addingTimeInterval(-1) : draft.end
            var rows = [
                PhoneToolsApprovalDetail(key: "title", label: String(localized: "Title"), value: draft.title),
                PhoneToolsApprovalDetail(key: "starts", label: String(localized: "Starts"), value: Self.display(draft.start, allDay: draft.allDay)),
                PhoneToolsApprovalDetail(key: "ends", label: String(localized: "Ends"), value: Self.display(lastDay, allDay: draft.allDay)),
                PhoneToolsApprovalDetail(key: "allDay", label: String(localized: "All-day"), value: draft.allDay ? String(localized: "Yes") : String(localized: "No")),
                PhoneToolsApprovalDetail(
                    key: "calendar",
                    label: String(localized: "Calendar"),
                    value: draft.calendarId.map { calendarTitle($0) ?? $0 } ?? defaultCalendarLabel
                ),
            ]
            rows.append(PhoneToolsApprovalDetail(key: "location", label: String(localized: "Location"), value: draft.location ?? String(localized: "None")))
            rows.append(PhoneToolsApprovalDetail(key: "notes", label: String(localized: "Notes"), value: draft.notes ?? String(localized: "None")))
            return rows
        }
    }

    /// A calendar's title once the calendar can be read; nil before access.
    private func calendarTitle(_ id: String) -> String? {
        guard calendar.authorization == .full else { return nil }
        return calendar.phoneCalendars().first { $0.id == id }?.title
    }

    private var defaultCalendarLabel: String {
        guard calendar.authorization == .full, let title = calendar.phoneCalendars().first(where: \.isDefault)?.title else {
            return String(localized: "Default calendar")
        }
        return String(localized: "\(title) (default)")
    }

    private static func display(_ date: Date, allDay: Bool) -> String {
        allDay ? date.formatted(date: .complete, time: .omitted) : date.formatted(date: .abbreviated, time: .shortened)
    }
}

// MARK: - This iPhone

extension PhoneToolsService {
    /// The phone tools This iPhone's session offers, with its own name for the sheet; nil while the experiment is
    /// off, so a session opened then offers none.
    func hostTools(sessionName: @escaping @Sendable () async -> String?) -> PiHostTools? {
        guard environment.isEnabled() else { return nil }
        let machine = DeviceHostIdentity.displayName(deviceModel: DeviceHostIdentity.currentDeviceModel())
        let tools = PhoneTool.allCases.map { tool in
            PiHostTools.Tool(
                name: tool.name,
                description: tool.description,
                inputSchemaJSON: PhoneToolJSON.encode(tool.inputSchema),
                outputSchemaJSON: PhoneToolJSON.encode(tool.outputSchema)
            )
        }
        return PiHostTools(tools: tools) { [weak self] name, argumentsJSON, caller in
            let sessionName = PhoneToolsMCPCaller.label(await sessionName())
            let model = caller.model.map { PhoneToolCaller.Model(provider: $0.provider, id: $0.id) }
            let result = await self?.call(
                name,
                argumentsJSON: argumentsJSON,
                caller: PhoneToolCaller(kind: .thisIPhone, machine: machine, sessionName: sessionName, model: model)
            ) ?? .failure(.phoneOffline, "Phone tools stopped.")
            return PiHostTools.Result(text: result.text, structuredJSON: result.structuredJSON, isError: result.isError)
        }
    }
}

extension PhoneToolsService.Environment {
    @MainActor static var live: Self {
        Self(
            isEnabled: { PlatformCapabilities.phoneTools },
            isActive: { UIApplication.shared.applicationState == .active },
            deviceKind: DeviceHostIdentity.deviceKind(deviceModel: DeviceHostIdentity.currentDeviceModel())
        )
    }
}
