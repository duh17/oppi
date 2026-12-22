import Foundation
import Testing
@testable import Oppi

/// Phone tools as paired servers reach them (`PhoneToolsService`): who must approve and what Always Allow covers,
/// the sheet's expiry and the background, iOS calendar access asked only after an approval, argument validation,
/// pages, and idempotent creates.
@MainActor
@Suite("Phone tools")
struct PhoneToolsServiceTests {
    /// A calendar in memory with the access iOS would answer.
    @MainActor
    final class Store: PhoneCalendarStore {
        var authorization: PhoneCalendarAuthorization
        let answer: PhoneCalendarAuthorization
        private(set) var accessRequests = 0
        /// Holds `requestFullAccess` until `releaseAccessRequest`, as the iOS alert waits for the owner.
        var holdsAccessRequest = false
        private(set) var heldAccessRequest: CheckedContinuation<Void, Never>?
        var events: [PhoneCalendarEvent] = []
        private var nextItem = 1

        init(_ authorization: PhoneCalendarAuthorization, answer: PhoneCalendarAuthorization = .full) {
            self.authorization = authorization
            self.answer = answer
        }

        func requestFullAccess() async {
            accessRequests += 1
            if holdsAccessRequest { await withCheckedContinuation { heldAccessRequest = $0 } }
            authorization = answer
        }

        func releaseAccessRequest() {
            heldAccessRequest?.resume()
            heldAccessRequest = nil
        }

        func phoneCalendars() -> [PhoneCalendarInfo] {
            [
                PhoneCalendarInfo(id: "home", title: "Home", source: "iCloud", color: "#1BADF8", writable: true, isDefault: true),
                PhoneCalendarInfo(id: "holidays", title: "Holidays", source: "Other", color: "#63DA38", writable: false, isDefault: false),
            ]
        }

        func phoneEvents(in interval: DateInterval, calendarIds: Set<String>?) -> [PhoneCalendarEvent] {
            events.filter { $0.end > interval.start && $0.start < interval.end && (calendarIds?.contains($0.calendarId) ?? true) }
        }

        func createEvent(_ draft: PhoneEventDraft) throws -> PhoneCalendarEvent {
            let calendar = draft.calendarId ?? "home"
            guard let info = phoneCalendars().first(where: { $0.id == calendar }) else { throw PhoneCalendarError.unknownCalendar(calendar) }
            guard info.writable else { throw PhoneCalendarError.readOnlyCalendar(info.title) }
            let event = PhoneCalendarEvent(
                id: PhoneCalendarEvent.occurrenceId(itemId: "item\(nextItem)", start: draft.start),
                title: draft.title, start: draft.start, end: draft.end, allDay: draft.allDay,
                location: draft.location, notes: draft.notes, calendarId: info.id, calendarTitle: info.title
            )
            nextItem += 1
            events.append(event)
            return event
        }
    }

    @MainActor
    final class Harness {
        let store: Store
        let approvals: ApprovalQueue<PhoneToolsApprovalRequest>
        let grants: PhoneToolsGrantStore
        let service: PhoneToolsService
        let directory: URL
        private let activity: Activity
        var active: Bool {
            get { activity.active }
            set { activity.active = newValue }
        }

        private final class Activity {
            var active = true
        }

        init(_ authorization: PhoneCalendarAuthorization = .full, answer: PhoneCalendarAuthorization = .full, timeout: Duration = .seconds(30)) {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneToolsTests-\(UUID().uuidString)")
            store = Store(authorization, answer: answer)
            approvals = ApprovalQueue(timeout: timeout)
            grants = PhoneToolsGrantStore(directory: directory)
            let activity = Activity()
            self.activity = activity
            service = PhoneToolsService(
                calendar: store,
                approvals: approvals,
                grants: grants,
                idempotency: PhoneToolsIdempotencyStore(directory: directory),
                environment: .init(isEnabled: { true }, isActive: { activity.active }, deviceKind: "iPhone")
            )
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        /// Starts a call; the sheet's answer is the test's.
        func start(_ tool: PhoneTool, _ arguments: JSONValue = [:], caller: PhoneToolCallerKind = .server, serverId: String = "studio-id") -> Task<PhoneToolResult, Never> {
            let service = service
            return Task { await service.call(tool.name, arguments: arguments, caller: Self.caller(caller, serverId: serverId)) }
        }

        /// A call that must not ask anyone.
        func call(_ tool: PhoneTool, _ arguments: JSONValue = [:], caller: PhoneToolCallerKind = .server) async -> PhoneToolResult {
            await service.call(tool.name, arguments: arguments, caller: Self.caller(caller))
        }

        /// Waits for the sheet and answers it.
        func answer(_ answer: ApprovalAnswer) async throws -> PhoneToolsApprovalRequest {
            let request = try await presented()
            approvals.answer(request.id, answer)
            return request
        }

        func presented() async throws -> PhoneToolsApprovalRequest {
            for _ in 0..<2_000 {
                if let presented = approvals.presented { return presented }
                try await Task.sleep(for: .milliseconds(1))
            }
            throw CancellationError()
        }

        /// Calls and allows once.
        func allowed(_ tool: PhoneTool, _ arguments: JSONValue = [:], caller: PhoneToolCallerKind = .server, answer: ApprovalAnswer = .allowOnce) async throws -> PhoneToolResult {
            let call = start(tool, arguments, caller: caller)
            _ = try await self.answer(answer)
            return await call.value
        }

        static func caller(_ kind: PhoneToolCallerKind, serverId: String = "studio-id") -> PhoneToolCaller {
            switch kind {
            case .localClient:
                PhoneToolCaller(kind: kind, machine: "studio", serverId: serverId, client: "Pi Roam")
            case .server:
                PhoneToolCaller(
                    kind: kind,
                    machine: "studio",
                    sessionName: "Plan the week",
                    model: .init(provider: "anthropic", id: "claude-sonnet-5-5"),
                    serverId: serverId
                )
            }
        }
    }

    private static let week: JSONValue = ["start": "2026-12-14T00:00:00-08:00", "end": "2026-12-21T00:00:00-08:00"]
    private static let lunch: JSONValue = [
        "title": "Lunch with Sam", "start": "2026-12-18T12:00:00-08:00", "end": "2026-12-18T13:00:00-08:00",
        "location": "Cafe", "idempotencyKey": "lunch-1",
    ]

    // MARK: - The switch

    @Test("phone tools are off until turned on, and a device that turned them on in Experiments keeps them on")
    func switchDefaultsOffAndKeepsTheExperimentsChoice() throws {
        let defaults = try #require(UserDefaults(suiteName: "PhoneToolsSwitch.\(UUID().uuidString)"))
        let fresh = SettingsStore(serverId: nil, device: DeviceAdapter(defaults: defaults), server: ServerAdapter { _ in nil })
        let setting = SettingsCatalog.phoneTools
        #expect(fresh.read(setting).current == false)
        #expect(!AppPreferenceStore.PhoneTools.isEnabled(in: defaults))

        // What Settings › Experiments › Phone Tools stored before the switch moved to the Phone page.
        defaults.set(true, forKey: "\(AppIdentifiers.subsystem).experiments.phoneTools")
        let upgraded = SettingsStore(serverId: nil, device: DeviceAdapter(defaults: defaults), server: ServerAdapter { _ in nil })
        #expect(upgraded.read(setting).current == true)
        #expect(AppPreferenceStore.PhoneTools.isEnabled(in: defaults))
    }

    // MARK: - Approval and Always Allow

    @Test("Always Allow covers one tool for one kind of caller, and removing it asks again")
    func grantScoping() async throws {
        let harness = Harness()
        let first = try await harness.allowed(.calendarEvents, Self.week, caller: .server, answer: .alwaysAllow)
        #expect(!first.isError, "\(first.text)")
        #expect(harness.grants.allows(.calendarEvents, for: .server))

        // The server's grant: no sheet for the server's next read.
        #expect(await harness.call(.calendarEvents, Self.week, caller: .server).isError == false)

        // Not for a local client's read, and not for the server's create.
        let local = harness.start(.calendarEvents, Self.week, caller: .localClient)
        let localSheet = try await harness.answer(.deny)
        #expect(localSheet.caller.kind == .localClient && localSheet.tool == .calendarEvents)
        #expect(await local.value.errorCode == .notApproved)
        let create = harness.start(.calendarCreateEvent, Self.lunch, caller: .server)
        let createSheet = try await harness.answer(.deny)
        #expect(createSheet.tool == .calendarCreateEvent)
        let denied = await create.value
        #expect(denied.errorCode == .notApproved && denied.text == "Denied on the iPhone.", "\(denied.text)")
        #expect(harness.store.events.isEmpty)

        // Removed: the server's read asks again. The grant survives a new store over the same folder until then.
        #expect(PhoneToolsGrantStore(directory: harness.directory).allows(.calendarEvents, for: .server))
        harness.grants.revoke(.init(tool: .calendarEvents, caller: .server))
        #expect(!PhoneToolsGrantStore(directory: harness.directory).allows(.calendarEvents, for: .server))
        let again = harness.start(.calendarEvents, Self.week, caller: .server)
        _ = try await harness.answer(.allowOnce)
        #expect(await again.value.isError == false)
        #expect(!harness.grants.allows(.calendarEvents, for: .server))
    }

    @Test("a local MCP client's calls are their own kind: a server's Always Allow never covers them, nor theirs a server's")
    func localClientGrantsAreTheirOwn() async throws {
        let harness = Harness()
        _ = try await harness.allowed(.calendarEvents, Self.week, caller: .server, answer: .alwaysAllow)

        let local = harness.start(.calendarEvents, Self.week, caller: .localClient)
        let sheet = try await harness.answer(.alwaysAllow)
        #expect(sheet.caller.kind == .localClient && sheet.caller.client == "Pi Roam" && sheet.caller.sessionName == nil)
        #expect(await local.value.isError == false)
        #expect(harness.grants.allows(.calendarEvents, for: .localClient))
        #expect(await harness.call(.calendarEvents, Self.week, caller: .localClient).isError == false)

        // Revoking the servers' grant leaves the local clients' in place, and the server asks again.
        harness.grants.revoke(.init(tool: .calendarEvents, caller: .server))
        #expect(harness.grants.allows(.calendarEvents, for: .localClient))
        let server = harness.start(.calendarEvents, Self.week, caller: .server)
        #expect(try await harness.answer(.deny).caller.kind == .server)
        #expect(await server.value.errorCode == .notApproved)
    }

    @Test("the sheet names the caller and every field the create adds")
    func sheetShowsTheCallerAndTheEvent() async throws {
        let harness = Harness()
        let call = harness.start(.calendarCreateEvent, Self.lunch, caller: .server)
        let request = try await harness.presented()
        #expect(request.title == "Add an event to your calendar?")
        #expect(request.caller.machine == "studio" && request.caller.sessionName == "Plan the week")
        #expect(request.caller.model == .init(provider: "anthropic", id: "claude-sonnet-5-5"))
        let values = Dictionary(uniqueKeysWithValues: request.details.map { ($0.key, $0.value) })
        #expect(values["title"] == "Lunch with Sam" && values["location"] == "Cafe" && values["allDay"] == "No")
        #expect(values["calendar"] == "Home (default)" && values["notes"] == "None", "\(values)")
        #expect(values["starts"] != nil && values["ends"] != nil)
        harness.approvals.answer(request.id, .allowOnce)
        let created = await call.value
        #expect(!created.isError, "\(created.text)")
        #expect(harness.store.events.map(\.title) == ["Lunch with Sam"])
    }

    @Test("an unanswered sheet expires as not approved")
    func expiry() async throws {
        let harness = Harness(timeout: .milliseconds(50))
        let result = await harness.call(.calendarList)
        #expect(result.errorCode == .notApproved && result.text == "Not answered on the iPhone.", "\(result.text)")
        #expect(harness.approvals.presented == nil)
    }

    @Test("Oppi going to the background denies every waiting sheet")
    func backgroundDenies() async throws {
        let harness = Harness()
        let first = harness.start(.calendarList)
        let second = harness.start(.calendarEvents, Self.week, caller: .server)
        _ = try await harness.presented()
        while harness.approvals.queue.count < 2 { try await Task.sleep(for: .milliseconds(1)) }
        harness.approvals.appEnteredBackground()
        for result in [await first.value, await second.value] {
            #expect(result.errorCode == .notApproved && result.text == "Oppi went to the background.", "\(result.text)")
        }
        #expect(harness.approvals.queue.isEmpty)
    }

    @Test("sheets queue one at a time, oldest first")
    func queueOrder() async throws {
        let harness = Harness()
        let first = harness.start(.calendarList)
        _ = try await harness.presented()
        let second = harness.start(.calendarEvents, Self.week)
        while harness.approvals.queue.count < 2 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(try await harness.answer(.allowOnce).tool == .calendarList)
        #expect(try await harness.answer(.allowOnce).tool == .calendarEvents)
        let firstResult = await first.value
        let secondResult = await second.value
        #expect(!firstResult.isError && !secondResult.isError)
    }

    @Test("a cancelled caller takes its sheet away")
    func cancellationDismisses() async throws {
        let harness = Harness()
        let call = harness.start(.calendarList)
        _ = try await harness.presented()
        call.cancel()
        #expect(await call.value.errorCode == .notApproved)
        #expect(harness.approvals.presented == nil)
    }

    @Test("a call cancelled while iOS asks for calendar access creates nothing")
    func cancelledDuringAccessRequest() async throws {
        let harness = Harness(.notDetermined, answer: .full)
        harness.store.holdsAccessRequest = true
        let call = harness.start(.calendarCreateEvent, Self.lunch, caller: .server)
        _ = try await harness.answer(.allowOnce)
        while harness.store.heldAccessRequest == nil { try await Task.sleep(for: .milliseconds(1)) }
        // The server gave up on the call while the alert showed (`notifications/cancelled`).
        call.cancel()
        harness.store.releaseAccessRequest()
        let result = await call.value
        #expect(result.errorCode == .notApproved, "\(result.text)")
        #expect(harness.store.events.isEmpty)
        // Not remembered: the same key adds the event once a later call is allowed.
        let retried = try await harness.allowed(.calendarCreateEvent, Self.lunch, caller: .server)
        #expect(retried.structured.objectValue?["duplicate"] == false, "\(retried.text)")
        #expect(harness.store.events.count == 1)
    }

    @Test("a call while Oppi is not active fails at once, with no sheet")
    func inactiveIsOffline() async throws {
        let harness = Harness()
        harness.active = false
        let result = await harness.call(.calendarList)
        #expect(result.errorCode == .phoneOffline && result.text == "Open Oppi on the iPhone and try again.", "\(result.text)")
        #expect(harness.approvals.queue.isEmpty)
    }

    // MARK: - Calendar access

    @Test("access is asked for only after the owner allows the first call")
    func permissionAfterApproval() async throws {
        let harness = Harness(.notDetermined, answer: .full)
        let denied = harness.start(.calendarList)
        _ = try await harness.answer(.deny)
        _ = await denied.value
        #expect(harness.store.accessRequests == 0)
        let allowed = try await harness.allowed(.calendarList)
        #expect(harness.store.accessRequests == 1)
        #expect(!allowed.isError && allowed.structured.objectValue?["calendars"]?.arrayValue?.count == 2, "\(allowed.text)")
    }

    @Test("access that is off, or write-only for a read, names the fix; write-only still adds events")
    func permissionMessages() async throws {
        let off = Harness(.notDetermined, answer: .denied)
        let refused = try await off.allowed(.calendarList)
        #expect(refused.errorCode == .permissionDenied)
        #expect(refused.text == "Calendar access is off for Oppi. Turn it on in Settings › Apps › Oppi › Calendars.")

        let writeOnly = Harness(.writeOnly)
        let read = try await writeOnly.allowed(.calendarEvents, Self.week)
        #expect(read.errorCode == .permissionDenied && read.text.contains("Allow Full Access"), "\(read.text)")
        let created = try await writeOnly.allowed(.calendarCreateEvent, Self.lunch)
        #expect(!created.isError, "\(created.text)")
        #expect(writeOnly.store.events.count == 1)
    }

    // MARK: - Arguments

    @Test("invalid arguments fail before anyone is asked")
    func validation() async throws {
        let harness = Harness()
        let cases: [(PhoneTool, JSONValue, String)] = [
            (.calendarCreateEvent, ["title": "Backwards", "start": "2026-12-18T13:00:00-08:00", "end": "2026-12-18T12:00:00-08:00"], "end must not be before start"),
            (.calendarCreateEvent, ["title": " ", "start": "2026-12-18", "end": "2026-12-18"], "title is required"),
            (.calendarCreateEvent, ["title": "x", "start": "next tuesday", "end": "2026-12-18"], "not an ISO 8601 date"),
            (.calendarCreateEvent, ["title": "x", "start": "2026-12-18", "end": "2026-12-18", "color": "red"], "Unknown argument color"),
            (.calendarEvents, ["start": "2026-01-01", "end": "2027-06-01"], "at most 366 days"),
            (.calendarEvents, ["start": "2026-12-18", "end": "2026-12-18"], "end must be after start"),
            (.calendarEvents, ["start": "2026-12-18", "end": "2026-12-19", "limit": 501], "limit must be"),
            (.calendarEvents, ["start": "2026-12-18", "end": "2026-12-19", "cursor": "bogus"], "cursor does not belong"),
            (.calendarList, ["extra": true], "Unknown argument extra"),
        ]
        for (tool, arguments, message) in cases {
            let result = await harness.call(tool, arguments)
            #expect(result.errorCode == .invalidArgs && result.text.contains(message), "\(tool) \(arguments): \(result.text)")
        }
        #expect(harness.approvals.queue.isEmpty)

        // An unknown calendar is checked against the calendar, after approval.
        let unknown = try await harness.allowed(.calendarEvents, ["start": "2026-12-18", "end": "2026-12-19", "calendarIds": ["nope"]])
        #expect(unknown.errorCode == .invalidArgs && unknown.text.contains("nope"), "\(unknown.text)")
        let readOnly = try await harness.allowed(.calendarCreateEvent, ["title": "x", "start": "2026-12-18", "end": "2026-12-18", "allDay": true, "calendarId": "holidays"])
        #expect(readOnly.errorCode == .invalidArgs && readOnly.text.contains("read-only"), "\(readOnly.text)")
    }

    @Test("an all-day date range covers whole days, the last one included")
    func allDayDates() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let request = try PhoneCreateEventRequest(["title": "Trip", "start": "2026-12-18", "end": "2026-12-20", "allDay": true], calendar: calendar)
        #expect(request.draft.start == calendar.date(from: DateComponents(year: 2026, month: 12, day: 18)))
        #expect(request.draft.end == calendar.date(from: DateComponents(year: 2026, month: 12, day: 21)))
    }

    // MARK: - Pages and ids

    @Test("events come in pages with an opaque cursor, and a created event's id is the id reads return")
    func pagesAndIds() async throws {
        let harness = Harness()
        harness.grants.allowAlways(.calendarEvents, for: .server)
        harness.grants.allowAlways(.calendarCreateEvent, for: .server)
        for day in 14...18 {
            let created = await harness.call(.calendarCreateEvent, [
                "title": .string("Standup \(day)"),
                "start": .string("2026-12-\(day)T09:00:00-08:00"),
                "end": .string("2026-12-\(day)T09:15:00-08:00"),
            ])
            #expect(!created.isError, "\(created.text)")
        }
        let firstCreated = harness.store.events[0].id

        var ids: [String] = []
        var arguments = Self.week.objectValue!
        arguments["limit"] = 2
        var pages = 0
        while true {
            let page = await harness.call(.calendarEvents, .object(arguments))
            #expect(!page.isError, "\(page.text)")
            let object = try #require(page.structured.objectValue)
            ids += (object["events"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
            pages += 1
            guard let cursor = object["nextCursor"]?.stringValue else { break }
            arguments["cursor"] = .string(cursor)
        }
        #expect(pages == 3 && ids.count == 5 && Set(ids).count == 5)
        #expect(ids.first == firstCreated)

        // The cursor belongs to its query.
        var other = arguments
        other["end"] = "2026-12-22T00:00:00-08:00"
        #expect(await harness.call(.calendarEvents, .object(other)).errorCode == .invalidArgs)

        // Events carry ISO 8601 with the offset.
        let first = await harness.call(.calendarEvents, Self.week)
        let start = first.structured.objectValue?["events"]?.arrayValue?.first?.objectValue?["start"]?.stringValue
        #expect(start.map { PhoneToolDates.parse($0)?.date } == harness.store.events.first?.start, "\(start ?? "")")
        #expect(start?.range(of: #"[+-]\d\d:\d\d$|Z$"#, options: .regularExpression) != nil, "\(start ?? "")")
    }

    @Test("a repeated idempotency key returns the first event; the same key with other fields is refused")
    func idempotentCreate() async throws {
        let harness = Harness()
        let first = try await harness.allowed(.calendarCreateEvent, Self.lunch)
        #expect(first.structured.objectValue?["duplicate"] == false)
        let firstId = first.structured.objectValue?["event"]?.objectValue?["id"]

        // No sheet, no second event.
        let repeated = await harness.call(.calendarCreateEvent, Self.lunch)
        #expect(repeated.structured.objectValue?["duplicate"] == true, "\(repeated.text)")
        #expect(repeated.structured.objectValue?["event"]?.objectValue?["id"] == firstId)
        #expect(harness.store.events.count == 1)

        var changed = Self.lunch.objectValue!
        changed["title"] = "Dinner with Sam"
        let conflict = await harness.call(.calendarCreateEvent, .object(changed))
        #expect(conflict.errorCode == .invalidArgs && conflict.text.contains("lunch-1"), "\(conflict.text)")

        // The key outlives the store's process, and belongs to its server.
        let reopened = PhoneToolsIdempotencyStore(directory: harness.directory)
        let fingerprint = try PhoneCreateEventRequest(Self.lunch.objectValue!).fingerprint
        #expect(reopened.lookup(key: "lunch-1", scope: Harness.caller(.server).idempotencyScope, fingerprint: fingerprint) != .new)
        #expect(reopened.lookup(key: "lunch-1", scope: Harness.caller(.server, serverId: "other-id").idempotencyScope, fingerprint: fingerprint) == .new)
    }

    @Test("two creates with one key in flight add one event; each server has its own keys")
    func idempotentCreatesInFlight() async throws {
        let harness = Harness()
        let first = harness.start(.calendarCreateEvent, Self.lunch, caller: .server)
        let sheet = try await harness.presented()
        let second = harness.start(.calendarCreateEvent, Self.lunch, caller: .server)
        // The second waits for the first: it asks nobody.
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.approvals.queue.map(\.id) == [sheet.id])
        harness.approvals.answer(sheet.id, .allowOnce)
        let firstResult = await first.value
        let secondResult = await second.value
        #expect(firstResult.structured.objectValue?["duplicate"] == false, "\(firstResult.text)")
        #expect(secondResult.structured.objectValue?["duplicate"] == true, "\(secondResult.text)")
        #expect(harness.store.events.count == 1)

        // Another paired server's same key is its own: it asks, and adds its event.
        let other = harness.start(.calendarCreateEvent, Self.lunch, caller: .server, serverId: "mini-id")
        _ = try await harness.answer(.allowOnce)
        #expect(await other.value.structured.objectValue?["duplicate"] == false)
        #expect(harness.store.events.count == 2)
    }

    @Test("a page stops at the byte budget and the cursor continues it")
    func pageByteBudget() async throws {
        let harness = Harness()
        harness.grants.allowAlways(.calendarEvents, for: .server)
        let notes = String(repeating: "Agenda and dial-in details. ", count: 110)
        let start = try #require(PhoneToolDates.parse("2026-12-15T09:00:00-08:00")?.date)
        harness.store.events = (0..<120).map { index in
            let at = start.addingTimeInterval(Double(index) * 600)
            return PhoneCalendarEvent(
                id: "e\(index)@1", title: "Meeting \(index)", start: at, end: at.addingTimeInterval(300), allDay: false,
                location: nil, notes: notes, calendarId: "home", calendarTitle: "Home"
            )
        }
        var arguments = Self.week.objectValue!
        arguments["limit"] = 120
        var ids: [String] = []
        var pages: [Int] = []
        while true {
            let page = await harness.call(.calendarEvents, .object(arguments), caller: .server)
            #expect(!page.isError, "\(page.text)")
            #expect(PhoneToolJSON.encode(page.structured).utf8.count <= PhoneToolsService.pageByteBudget + 1_024)
            let object = try #require(page.structured.objectValue)
            let events = object["events"]?.arrayValue ?? []
            pages.append(events.count)
            ids += events.compactMap { $0.objectValue?["id"]?.stringValue }
            guard let cursor = object["nextCursor"]?.stringValue else { break }
            arguments["cursor"] = .string(cursor)
        }
        #expect(pages.count > 1 && pages[0] < 120, "\(pages)")
        #expect(ids == harness.store.events.map(\.id))
    }

    @Test("remembered keys expire after 30 days")
    func idempotencyExpires() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneToolsTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let event = PhoneCalendarEvent(id: "a@1", title: "A", start: now, end: now, allDay: false, location: nil, notes: nil, calendarId: "home", calendarTitle: "Home")
        let store = PhoneToolsIdempotencyStore(directory: directory) { now }
        store.remember(key: "k", scope: "server:studio-id", fingerprint: "f", event: event)
        #expect(store.lookup(key: "k", scope: "server:studio-id", fingerprint: "f") == .duplicate(event))
        now = now.addingTimeInterval(PhoneToolsIdempotencyStore.lifetime + 1)
        #expect(store.lookup(key: "k", scope: "server:studio-id", fingerprint: "f") == .new)
    }

    @Test("stored Always Allow grants with an unknown caller kind keep the kinds this build knows")
    func storedGrantsDropUnknownCallerKind() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneToolsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stored = """
        [{"tool":"calendar_list","caller":"thisIPhone"},{"tool":"calendar_events","caller":"server"},{"tool":"calendar_create_event","caller":"localClient"}]
        """
        try Data(stored.utf8).write(to: directory.appendingPathComponent("approvals.json"))

        let grants = PhoneToolsGrantStore(directory: directory)
        #expect(grants.grants == Set([
            PhoneToolsGrantStore.Grant(tool: .calendarEvents, caller: .server),
            PhoneToolsGrantStore.Grant(tool: .calendarCreateEvent, caller: .localClient),
        ]))
        #expect(grants.allows(.calendarEvents, for: .server))
        #expect(grants.allows(.calendarCreateEvent, for: .localClient))

        grants.revoke(.init(tool: .calendarEvents, caller: .server))
        let reopened = PhoneToolsGrantStore(directory: directory)
        #expect(reopened.grants == Set([.init(tool: .calendarCreateEvent, caller: .localClient)]))
    }

    @Test("stored created events under a scope this build no longer uses still decode and keep the server scopes")
    func storedIdempotencyKeepsKnownScopes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneToolsTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let event = PhoneCalendarEvent(
            id: "a@1", title: "A", start: now, end: now, allDay: false,
            location: nil, notes: nil, calendarId: "home", calendarTitle: "Home"
        )
        let store = PhoneToolsIdempotencyStore(directory: directory) { now }
        store.remember(key: "lunch-1", scope: "thisIPhone", fingerprint: "old", event: event)
        store.remember(key: "lunch-1", scope: "server:studio-id", fingerprint: "new", event: event)

        let reopened = PhoneToolsIdempotencyStore(directory: directory) { now }
        #expect(reopened.lookup(key: "lunch-1", scope: "server:studio-id", fingerprint: "new") == .duplicate(event))
        #expect(reopened.lookup(key: "lunch-1", scope: "localClient:studio-id", fingerprint: "x") == .new)
    }

    // MARK: - Definitions

    @Test("every tool declares its schemas and annotations; reads are read-only, the create is not destructive")
    func definitions() {
        for tool in PhoneTool.allCases {
            #expect(tool.inputSchema.objectValue?["type"] == "object")
            // Short enough that code mode's api() shows it inline.
            #expect(tool.description.count <= 400, "\(tool): \(tool.description.count)")
            let output = tool.outputSchema.objectValue?["properties"]?.objectValue
            #expect(output?["error"] != nil, "\(tool)")
            #expect(tool.annotations.readOnly == !tool.isWrite)
            #expect(tool.annotations.destructive == false)
        }
        #expect(PhoneTool.calendarCreateEvent.inputSchema.objectValue?["required"] == ["title", "start", "end"])
    }
}
