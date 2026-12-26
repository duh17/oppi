import Foundation
import Testing
import UIKit
@testable import Oppi

/// The calendar's day, from the server's answer in `protocol/schedule-calendar.json`
/// (Wed Nov 11 2026, now 8:42 AM Pacific): what each entry's outcome is, how the night
/// folds, where now sits, what the day sums to, and the words for time.
@Suite("Schedule calendar agenda")
struct ScheduleCalendarAgendaTests {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .gmt
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    private static func response() throws -> ScheduleCalendarResponse {
        struct Fixture: Decodable { let body: ScheduleCalendarResponse }
        return try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("schedule-calendar.json")).body
    }

    /// The app's live copy of session `id`, as the session store holds it.
    private static func live(_ id: String, _ status: SessionStatus, _ programStatus: ProgramStatus, cost: Double) -> Session {
        Session(
            id: id, status: status, createdAt: programStatus.since, lastActivity: programStatus.since,
            programStatus: programStatus, messageCount: 4, tokens: TokenUsage(input: 0, output: 0), cost: cost
        )
    }

    private static func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso) ?? .distantPast
    }

    @Test("every entry shape in the contract reads as its outcome")
    func outcomesFromTheContract() throws {
        let response = try Self.response()
        #expect(response.now == Self.date("2026-11-11T16:42:00Z"))
        let agenda = ScheduleCalendarAgenda(response: response)
        let outcomes = Dictionary(uniqueKeysWithValues: agenda.items.map { ($0.runId ?? $0.id, $0.outcome) })
        #expect(outcomes["run-kypu"] == .done)
        #expect(outcomes["run-night"] == .running)
        #expect(outcomes["run-mirror"] == .didNotStart)
        #expect(outcomes["run-digest"] == .failed)
        #expect(outcomes["run-jobs"] == .needsYou(.question))
        #expect(outcomes["run-nanny-manual"] == .starting)
        #expect(agenda.items.filter { $0.outcome == .upcoming }.count == 3)

        let digest = try #require(agenda.items.first { $0.runId == "run-digest" })
        #expect(digest.cost == 1.65)
        #expect(digest.workspaceId == "chaosdonkey")
        #expect(digest.model == "anthropic/claude-opus-5-5")
        // Milliseconds decoded as Double: compare to the millisecond.
        #expect(abs((digest.duration(now: response.now) ?? 0) - (5 * 60 + 8)) < 0.001)
        let hawaii = try #require(agenda.items.first { $0.scheduleId == "hawaii01" })
        #expect(hawaii.sendsIntoExistingSession)

        // A failed run carries the session's error, a waiting one its question; a run that
        // is fine carries neither.
        #expect(digest.sessionMessage == "Provider returned 529")
        #expect(agenda.items.first { $0.runId == "run-jobs" }?.sessionMessage == "Apply to these three?")
        #expect(agenda.items.first { $0.runId == "run-kypu" }?.sessionMessage == nil)
        #expect(agenda.items.first { $0.runId == "run-mirror" }?.runError == "approval_required_noninteractive: bash git push")
    }

    @Test("the night folds two or more clean runs; problems and running runs break out")
    func nightBand() throws {
        var response = try Self.response()
        // A second clean night run, so the night has something to fold.
        let journal = Self.date("2026-11-11T08:15:00Z")
        response.schedules.append(ScheduleCalendarSchedule(
            id: "journal1", name: "Daily life journal", status: .active,
            trigger: .cron(expression: "15 0 * * *", timeZone: "America/Los_Angeles"),
            action: AgentScheduleActionSummary(type: .newSession, workspaceId: "notes", promptChars: 10),
            upcomingTruncated: false
        ))
        response.entries.append(ScheduleCalendarEntry(
            scheduleId: "journal1", slotKey: "cron:x", at: journal,
            run: ScheduleCalendarRun(
                id: "run-journal", kind: .due, status: .completed, createdAt: journal,
                session: ScheduleCalendarSession(
                    id: "sess-journal", status: .stopped,
                    programStatus: ProgramStatus(state: .done, since: journal.addingTimeInterval(120)), cost: 0.3
                )
            )
        ))
        let agenda = ScheduleCalendarAgenda(response: response)
        let now = response.now

        let (night, _) = agenda.rows(on: now, now: now, calendar: Self.calendar)
        guard case .cluster(let cluster) = night.first else {
            Issue.record("The night opens with its cluster: \(night)")
            return
        }
        #expect(cluster.id == "cluster.2026-11-11")
        #expect(cluster.items.map(\.runId) == ["run-kypu", "run-journal"])
        #expect(abs((cluster.totalCost ?? 0) - 0.72) < 0.001)
        #expect(night.dropFirst().map(Self.runId) == ["run-night"], "Running breaks out at its time")

        let (expanded, _) = agenda.rows(on: now, now: now, calendar: Self.calendar, expandedClusters: [cluster.id])
        #expect(expanded.map(Self.runId) == [nil, "run-kypu", "run-journal", "run-night"], "Expanded, the runs follow their cluster")

        // One clean run alone is a quiet row, not a cluster of one.
        let single = ScheduleCalendarAgenda(response: try Self.response())
        #expect(single.rows(on: now, now: now, calendar: Self.calendar).night.map(Self.runId) == ["run-kypu", "run-night"])
    }

    @Test("now sits before the first row still to come, on today only")
    func nowLine() throws {
        let response = try Self.response()
        let agenda = ScheduleCalendarAgenda(response: response)
        let (_, day) = agenda.rows(on: response.now, now: response.now, calendar: Self.calendar)
        let labels = day.map { row -> String in
            switch row {
            case .now: "now"
            case .entry(let item): item.runId ?? item.scheduleId
            case .cluster: "cluster"
            case .event(let event, _): event.id
            }
        }
        #expect(labels == ["run-mirror", "run-digest", "run-jobs", "run-nanny-manual", "now", "hawaii01", "nanny917", "nanny917"])

        let tomorrow = try #require(Self.calendar.date(byAdding: .day, value: 1, to: response.now))
        let (night, later) = agenda.rows(on: tomorrow, now: response.now, calendar: Self.calendar)
        #expect(!(night + later).contains(.now(response.now)), "Another day has no now line")
    }

    @Test("a run sent into an existing session reads Sent with no cost, whatever that session does now")
    func existingSessionSend() throws {
        var response = try Self.response()
        let sentAt = Self.date("2026-11-10T17:00:00Z")
        // Yesterday's send into the session that today's one-shot also sends into. The
        // session is busy now and has cost $40 over its life.
        let session = ScheduleCalendarSession(
            id: "sess-hawaii", status: .busy,
            programStatus: ProgramStatus(state: .working, since: response.now), cost: 40
        )
        response.entries.append(ScheduleCalendarEntry(
            scheduleId: "hawaii01", slotKey: "manual:yesterday", at: sentAt,
            run: ScheduleCalendarRun(
                id: "run-hawaii", kind: .manual, status: .completed, createdAt: sentAt,
                promptDispatch: "delivered", session: session
            )
        ))
        let live = Self.live(
            "sess-hawaii", .ready, ProgramStatus(state: .blocked, kind: .question, since: response.now), cost: 41
        )
        let agenda = ScheduleCalendarAgenda(response: response, live: ["sess-hawaii": live])
        let sent = try #require(agenda.items.first { $0.runId == "run-hawaii" })
        #expect(sent.outcome == .sent)
        #expect(sent.cost == nil)
        #expect(sent.duration(now: response.now) == nil)
        #expect(sent.sessionId == "sess-hawaii", "It still opens that session")
        let summary = agenda.summary(on: sentAt, calendar: Self.calendar)
        #expect(summary.done == 1 && summary.running == 0 && summary.needsYou == 0)
        #expect(summary.cost == 0, "The session's lifetime cost is not this day's")

        // Until its dispatch finishes it is starting; a failed dispatch never sent.
        for (status, outcome) in [(AgentScheduleRunStatus.pending, ScheduleCalendarOutcome.starting), (.failed, .didNotStart)] {
            #expect(ScheduleCalendarOutcome.resolve(
                run: ScheduleCalendarRun(id: "r", kind: .due, status: status, createdAt: sentAt, session: session),
                session: nil, sendsIntoExistingSession: true
            ) == outcome)
        }
    }

    @Test("a run status this version does not know decodes and draws neutral")
    func unknownRunStatus() throws {
        let json = Data("""
        {"scheduleId":"nanny917","slotKey":"cron:1","at":1794416400000,
         "run":{"id":"run-skipped","kind":"due","status":"skipped","createdAt":1794416400000}}
        """.utf8)
        var response = try Self.response()
        response.entries = [try JSONDecoder().decode(ScheduleCalendarEntry.self, from: json)]
        let agenda = ScheduleCalendarAgenda(response: response)
        let item = try #require(agenda.items.first)
        #expect(item.outcome == .other)
        #expect(!item.outcome.isFailure && !item.outcome.isClean)
        #expect(agenda.summary(on: item.at, calendar: Self.calendar).isEmpty, "It counts as nothing the app can name")
    }

    @Test("a day with nothing run yet has only what is upcoming to say")
    func upcomingOnlyDay() throws {
        var response = try Self.response()
        response.entries.removeAll { $0.run != nil }
        let summary = ScheduleCalendarAgenda(response: response).summary(on: response.now, calendar: Self.calendar)
        #expect(summary.upcoming == 3)
        #expect(!summary.hasRuns && !summary.isEmpty)
    }

    @Test("every occurrence at the next due minute is next")
    func nextUpcomingTime() throws {
        let response = try Self.response()
        let agenda = ScheduleCalendarAgenda(response: response)
        let next = try #require(agenda.nextUpcomingTime(after: response.now))
        #expect(next == Self.date("2026-11-11T17:00:00Z"))
        #expect(agenda.items.filter { $0.outcome == .upcoming && $0.at == next }.map(\.scheduleId) == ["hawaii01", "nanny917"])
    }

    @Test("a schedule whose later runs the server left out says so from its last listed day on")
    func truncatedSchedules() throws {
        var response = try Self.response()
        // Nanny's occurrences were cut after today's 5 PM.
        let index = try #require(response.schedules.firstIndex { $0.id == "nanny917" })
        response.schedules[index].upcomingTruncated = true
        response.schedules.removeAll { $0.id == "pulse015" }
        let agenda = ScheduleCalendarAgenda(response: response)
        let calendar = Self.calendar
        let day = { (offset: Int) in calendar.date(byAdding: .day, value: offset, to: response.now) ?? response.now }
        #expect(agenda.truncatedSchedules(on: day(0), now: response.now, calendar: calendar) == [response.schedules[index].name])
        #expect(agenda.truncatedSchedules(on: day(1), now: response.now, calendar: calendar).count == 1)
        #expect(agenda.truncatedSchedules(on: day(-1), now: response.now, calendar: calendar).isEmpty, "A past day is whole")
    }

    @Test("the day sums each outcome and each run's cost, its subagents' included")
    func summary() throws {
        let response = try Self.response()
        let agenda = ScheduleCalendarAgenda(response: response)
        let summary = agenda.summary(on: response.now, calendar: Self.calendar)
        #expect(summary.done == 1)
        #expect(summary.running == 2, "Running and starting")
        #expect(summary.failed == 2, "Failed and didn't start")
        #expect(summary.needsYou == 1)
        #expect(summary.upcoming == 3, "The two at 9:00 and Nanny's 5 PM, which is tomorrow in UTC but today here")
        // The night run's $4.88 plus its child's $3.10 and grandchild's $0.74.
        #expect(abs((summary.cost ?? 0) - (0.42 + 4.88 + 3.10 + 0.74 + 1.65 + 0.58)) < 0.001)

        let health = agenda.health(on: response.now, calendar: Self.calendar)
        #expect(health.hasFailure && health.needsYou && health.ran && health.hasUpcoming)
    }

    @Test("the app's live session overrides the answer's outcome and cost")
    func liveSessionWins() throws {
        let response = try Self.response()
        let blocked = Self.live(
            "sess-night", .ready, ProgramStatus(state: .blocked, kind: .permission, since: response.now), cost: 5.10
        )
        let agenda = ScheduleCalendarAgenda(response: response, live: ["sess-night": blocked])
        let night = try #require(agenda.items.first { $0.runId == "run-night" })
        #expect(night.outcome == .needsYou(.needsApproval))
        #expect(abs((night.cost ?? 0) - (5.10 + 3.10 + 0.74)) < 0.001)
    }

    @Test("a run costs its session plus every subagent under it, and the live copy patches a subagent too")
    func runCostsItsSubagents() throws {
        let response = try Self.response()
        let night = try #require(ScheduleCalendarAgenda(response: response).items.first { $0.runId == "run-night" })
        #expect(night.subagents.sessions.map(\.id) == ["sess-night-worker", "sess-night-scout"], "Child and grandchild")
        #expect(abs((night.cost ?? 0) - (4.88 + 3.10 + 0.74)) < 0.001)
        #expect(abs(night.subagents.cost - (3.10 + 0.74)) < 0.001)
        #expect(ScheduleCalendarAgenda(response: response).items.first { $0.runId == "run-kypu" }?.subagents.isEmpty == true)

        // The scout settles and spends more before the next fetch.
        let settled = Self.live("sess-night-scout", .stopped, ProgramStatus(state: .done, since: response.now), cost: 1.20)
        let live = try #require(ScheduleCalendarAgenda(response: response, live: ["sess-night-scout": settled])
            .items.first { $0.runId == "run-night" })
        #expect(abs((live.cost ?? 0) - (4.88 + 3.10 + 1.20)) < 0.001)
        #expect(live.subagents.sessions.last?.status == .stopped)
        let strip = SessionThreadStripSummary(descendants: live.subagents.sessions) { SessionListPresentation.classify($0) }
        #expect(!strip.isActive, "No subagent works any more, so the strip draws no dots")
        #expect(strip.text == "2 stopped")
    }

    @Test("a server that marks its sessions gets no strip of a run's subagents")
    func noStripWhereSessionsAreMarked() throws {
        var response = try Self.response()
        let index = try #require(response.entries.firstIndex { $0.run?.id == "run-night" })
        var children = try #require(response.entries[index].run?.session?.descendants)
        for child in children.indices { children[child].standing = SessionStanding(mark: nil) }
        response.entries[index].run?.session?.descendants = children
        #expect(ScheduleCalendarAgenda(response: response).items.first { $0.runId == "run-night" }?.subagents.isEmpty == true)
    }

    @Test("a night cluster adds its runs' subagents; a send into an existing session gets none")
    func clusterAndSendsCountSubagentsOnce() throws {
        var response = try Self.response()
        let journal = Self.date("2026-11-11T08:15:00Z")
        let child = try #require(response.entries.first { $0.run?.id == "run-night" }?.run?.session?.descendants.first)
        response.schedules.append(ScheduleCalendarSchedule(
            id: "journal1", name: "Daily life journal", status: .active,
            trigger: .cron(expression: "15 0 * * *", timeZone: "America/Los_Angeles"),
            action: AgentScheduleActionSummary(type: .newSession, workspaceId: "notes", promptChars: 10),
            upcomingTruncated: false
        ))
        response.entries.append(ScheduleCalendarEntry(
            scheduleId: "journal1", slotKey: "cron:x", at: journal,
            run: ScheduleCalendarRun(
                id: "run-journal", kind: .due, status: .completed, createdAt: journal,
                session: ScheduleCalendarSession(
                    id: "sess-journal", status: .stopped,
                    programStatus: ProgramStatus(state: .done, since: journal.addingTimeInterval(120)), cost: 0.3,
                    descendants: [child]
                )
            )
        ))
        // Yesterday's send into a session whose children the server would not list; one the
        // app decoded anyway still costs the send nothing.
        let sentAt = Self.date("2026-11-10T17:00:00Z")
        response.entries.append(ScheduleCalendarEntry(
            scheduleId: "hawaii01", slotKey: "manual:yesterday", at: sentAt,
            run: ScheduleCalendarRun(
                id: "run-hawaii", kind: .manual, status: .completed, createdAt: sentAt, promptDispatch: "delivered",
                session: ScheduleCalendarSession(id: "sess-hawaii", status: .busy, cost: 40, descendants: [child])
            )
        ))
        let agenda = ScheduleCalendarAgenda(response: response)

        guard case .cluster(let cluster) = agenda.rows(on: response.now, now: response.now, calendar: Self.calendar).night.first else {
            Issue.record("The night opens with its cluster")
            return
        }
        #expect(abs((cluster.totalCost ?? 0) - (0.42 + 0.3 + 3.10)) < 0.001)
        let sent = try #require(agenda.items.first { $0.runId == "run-hawaii" })
        #expect(sent.cost == nil && sent.subagents.isEmpty)
        #expect(agenda.summary(on: sentAt, calendar: Self.calendar).cost == 0)
    }

    // MARK: - A server that marks its sessions

    /// Runs of one schedule from 9 AM on, a minute apart, each with its session's fields as JSON.
    private static func answer(_ sessions: [String]) throws -> ScheduleCalendarResponse {
        var response = try Self.response()
        let nine = Self.date("2026-11-11T17:00:00Z")
        response.now = nine.addingTimeInterval(3_600)
        response.entries = try sessions.enumerated().map { index, fields in
            let at = Int(nine.timeIntervalSince1970 * 1_000) + index * 60_000
            return try JSONDecoder().decode(ScheduleCalendarEntry.self, from: Data("""
            {"scheduleId":"nanny917","slotKey":"cron:\(at)","at":\(at),
             "run":{"id":"run-\(index)","kind":"due","status":"completed","createdAt":\(at),
                    "session":{"id":"sess-\(index)",\(fields)}}}
            """.utf8))
        }
        return response
    }

    /// A session list's row of `sess-0`.
    private static func row(_ fields: String, cost: Double = 0) throws -> [String: Session] {
        let row = try JSONDecoder().decode(SessionSummary.self, from: Data("""
        {"id":"sess-0","createdAt":1000,"lastActivity":2000,"messageCount":1,
         "tokens":{"input":0,"output":0},"cost":\(cost),\(fields)}
        """.utf8))
        return [row.id: row.session]
    }

    @Test("a session's mark decides its run's outcome, from the list's row or the calendar's answer", arguments: [
        (#""status":"ready","mark":"needs_you""#, ScheduleCalendarOutcome.needsYou(.question), nil),
        (#""status":"busy","mark":"needs_you""#, .needsYou(.question), nil),
        (#""status":"error","mark":"failed","reason":"No credit""#, .failed, "No credit"),
        (#""status":"busy","mark":"working""#, .running, nil),
        (#""status":"ready","mark":"unread""#, .done, nil),
        (#""status":"ready","mark":null"#, .done, nil),
    ] as [(String, ScheduleCalendarOutcome, String?)])
    func theMarkDecides(fields: String, outcome: ScheduleCalendarOutcome, said: String?) throws {
        let live = try Self.row(fields)
        let settled = try Self.answer([#""status":"ready","cost":0.2"#])
        let fromTheRow = try #require(ScheduleCalendarAgenda(response: settled, live: live).items.first)
        #expect(fromTheRow.outcome == outcome)
        #expect(fromTheRow.sessionMessage == said)

        let marked = try Self.answer([fields + #","cost":0.2"#])
        let fromTheAnswer = try #require(ScheduleCalendarAgenda(response: marked).items.first)
        #expect(fromTheAnswer.outcome == outcome)
        #expect(fromTheAnswer.sessionMessage == said)
    }

    @Test("a skipped run says so, in grey with its reason, and marks no day as failed; without the field it didn't start")
    @MainActor
    func aSkippedRun() throws {
        func answer(_ extra: String) throws -> ScheduleCalendarResponse {
            var response = try Self.answer([#""status":"ready""#])
            let at = Int(response.entries[0].at.timeIntervalSince1970 * 1_000)
            response.entries = [try JSONDecoder().decode(ScheduleCalendarEntry.self, from: Data("""
            {"scheduleId":"nanny917","slotKey":"cron:\(at)","at":\(at),
             "run":{"id":"r","kind":"due","status":"failed","createdAt":\(at),"error":"The Pi was off"\(extra)}}
            """.utf8))]
            return response
        }
        let response = try answer(#","skipped":true"#)
        let agenda = ScheduleCalendarAgenda(response: response)
        let item = try #require(agenda.items.first)
        #expect(item.outcome == .skipped)
        #expect(ScheduleCalendarRowViews.failureReason(item) == "The Pi was off")
        let palette = ThemeID.dark.palette
        #expect(ScheduleCalendarOutcomeStyle(item.outcome, palette: palette).color == palette.ui.comment)
        #expect(agenda.summary(on: response.now, calendar: Self.calendar).failed == 0)
        #expect(agenda.health(on: response.now, calendar: Self.calendar) == .init())
        #expect(agenda.monthMark(on: response.now, calendar: Self.calendar) == nil)
        let last = ScheduleListOverview(agenda: agenda, now: response.now).facts["nanny917"]?.last
        #expect(last?.outcome == .skipped)

        let plain = ScheduleCalendarAgenda(response: try answer(""))
        #expect(plain.items.first?.outcome == .didNotStart)
        #expect(plain.health(on: response.now, calendar: Self.calendar).hasFailure)
    }

    @Test("a completed run with an error and no session failed with that error, everywhere; skipped still wins")
    @MainActor
    func aFailedRunWhoseSessionIsPutAway() throws {
        // At 1, 2 and 3 AM: two clean runs, then one the server gives only the error of.
        func answer(_ extra: String) throws -> ScheduleCalendarResponse {
            var response = try Self.answer(Array(repeating: #""status":"ready","mark":null"#, count: 3))
            for index in response.entries.indices {
                response.entries[index].at = Self.date("2026-11-11T09:00:00Z").addingTimeInterval(Double(index) * 3_600)
            }
            response.entries[2].run = try JSONDecoder().decode(ScheduleCalendarRun.self, from: Data("""
            {"id":"away","kind":"due","status":"completed","createdAt":1794393600000,"error":"no_credit: at Anthropic"\(extra)}
            """.utf8))
            return response
        }
        let response = try answer("")
        let agenda = ScheduleCalendarAgenda(response: response)
        let last = try #require(ScheduleListOverview(agenda: agenda, now: response.now).facts["nanny917"]?.last)
        #expect(last.runId == "away")
        #expect(last.outcome == .failed)
        #expect(ScheduleCalendarRowViews.failureReason(last) == "no credit: at Anthropic")
        let day = agenda.summary(on: response.now, calendar: Self.calendar)
        #expect(day.failed == 1 && day.done == 2)
        let night = agenda.rows(on: response.now, now: response.now, calendar: Self.calendar).night
        guard case .cluster(let cluster) = night.first else {
            Issue.record("The night opens with its cluster: \(night)")
            return
        }
        #expect(cluster.items.map(\.runId) == ["run-0", "run-1"])
        #expect(night.dropFirst().map(Self.runId) == ["away"], "A failure isn't in the clean group")
        #expect(agenda.health(on: response.now, calendar: Self.calendar).hasFailure)
        #expect(agenda.monthMark(on: response.now, calendar: Self.calendar) == .ran(hasFailure: true, needsYou: false, cost: nil))

        let skipped = ScheduleCalendarAgenda(response: try answer(#","skipped":true"#))
        #expect(skipped.items.last?.outcome == .skipped)
        #expect(!skipped.health(on: response.now, calendar: Self.calendar).hasFailure)
    }

    @Test("a run whose session is put away has no session, opens one all the same, and is the last run's session")
    func aPutAwaySession() throws {
        var response = try Self.answer([#""status":"ready""#, #""status":"ready""#, #""status":"ready""#])
        for (index, field) in [(1, #","archivedSessionId":"sess-away""#), (2, "")] {
            response.entries[index].run = try JSONDecoder().decode(ScheduleCalendarRun.self, from: Data("""
            {"id":"run-\(index)","kind":"due","status":"completed","createdAt":1794393600000\(field)}
            """.utf8))
        }
        let agenda = ScheduleCalendarAgenda(response: response)
        #expect(agenda.items.map(\.sessionId) == ["sess-0", nil, nil])
        #expect(agenda.items.map(\.archivedSessionId) == [nil, "sess-away", nil])
        #expect(agenda.items.map(\.opensSession) == [true, true, false])
        #expect(agenda.lastSession(of: "nanny917", before: response.now)?.runId == "run-1")
    }

    private static let cut = #""status":"ready","cost":0.2,"programStatus":{"state":"error","message":"Stopped at its time limit","since":1000}"#
    private static let asks = #""status":"ready","cost":0.2,"programStatus":{"state":"blocked","kind":"question","message":"Which one?","since":1000}"#

    @Test("a problem the calendar knows stands over a loaded mark that would read Done, but not over one that says more", arguments: [
        (cut, #""status":"ready","mark":null"#, ScheduleCalendarOutcome.failed, "Stopped at its time limit"),
        (cut, #""status":"ready","mark":"unread""#, .failed, "Stopped at its time limit"),
        (cut, #""status":"busy","mark":null"#, .running, nil),
        (cut, #""status":"ready","mark":"needs_you""#, .needsYou(.question), nil),
        (cut, #""status":"ready","mark":"failed","reason":"No credit""#, .failed, "No credit"),
        (asks, #""status":"ready","mark":null"#, .needsYou(.question), "Which one?"),
        (asks, #""status":"ready","mark":"unread""#, .done, nil),
        (asks, #""status":"busy","mark":"working""#, .running, nil),
    ] as [(String, String, ScheduleCalendarOutcome, String?)])
    func theCalendarsProblem(served: String, loaded: String, outcome: ScheduleCalendarOutcome, said: String?) throws {
        let response = try Self.answer([served])
        let agenda = ScheduleCalendarAgenda(response: response, live: try Self.row(loaded))
        let item = try #require(agenda.items.first)
        #expect(item.outcome == outcome)
        #expect(item.sessionMessage == said)
        #expect(agenda.monthMark(on: response.now, calendar: Self.calendar)
            == .ran(hasFailure: outcome == .failed, needsYou: outcome.isNeedsYou, cost: 0.2))
    }

    @Test("a loaded session that hasn't changed since before the calendar was read doesn't keep an ended run open", arguments: [
        (cut, #""status":"busy","mark":"working""#, ScheduleCalendarOutcome.failed, "Stopped at its time limit"),
        (#""status":"ready","programStatus":{"state":"done","since":2000}"#, #""status":"ready","mark":"needs_you""#, .done, nil),
        (#""status":"busy","programStatus":{"state":"working","since":1000}"#, #""status":"busy","mark":"working""#, .running, nil),
        (asks, #""status":"ready","mark":"unread""#, .done, nil),
    ] as [(String, String, ScheduleCalendarOutcome, String?)])
    func theNewerOneWins(served: String, loaded: String, outcome: ScheduleCalendarOutcome, said: String?) throws {
        let response = try Self.answer([served])
        let live = try Self.row(loaded)
        let facts = ScheduleCalendarAgenda.facts(of: Array(live.values))
        let item = try #require(ScheduleCalendarAgenda(response: response, live: live, asRead: facts).items.first)
        #expect(item.outcome == outcome)
        #expect(item.sessionMessage == said)
        // One that changed since is the newer one.
        let before = ScheduleCalendarAgenda.facts(of: Array(try Self.row(#""status":"ready","mark":"failed""#).values))
        #expect(ScheduleCalendarAgenda(response: response, live: live, asRead: before).items.first?.outcome
            == ScheduleCalendarAgenda(response: response, live: live).items.first?.outcome)
    }

    @Test("an ordinary server saves a session a little late: one that works stays Running over an answer read after it")
    func anOrdinaryServersLateAnswer() throws {
        let live = try Self.row(#""status":"busy","programStatus":{"state":"working","since":2000}"#)
        let agenda = ScheduleCalendarAgenda(
            response: try Self.answer([#""status":"ready","programStatus":{"state":"idle","since":1000}"#]),
            live: live, asRead: ScheduleCalendarAgenda.facts(of: Array(live.values))
        )
        #expect(agenda.items.first?.outcome == .running)
    }

    @Test("an ordinary server's loaded session stands over the calendar's problem", arguments: [cut, asks])
    func anOrdinaryLoadedSessionWins(served: String) throws {
        let settled = try Self.row(#""status":"ready","programStatus":{"state":"done","since":2000}"#, cost: 0.5)
        let item = try #require(ScheduleCalendarAgenda(response: try Self.answer([served]), live: settled).items.first)
        #expect(item.outcome == .done)
        #expect(item.sessionMessage == nil)
        #expect(item.cost == 0.5)
    }

    @Test("without a mark a run goes by its program status, as before")
    func withoutAMark() throws {
        let response = try Self.answer([#""status":"ready","cost":0.2"#])
        let asking = try Self.row(#""status":"ready","programStatus":{"state":"blocked","kind":"permission","message":"Push?","since":1000}"#)
        let item = try #require(ScheduleCalendarAgenda(response: response, live: asking).items.first)
        #expect(item.outcome == .needsYou(.needsApproval))
        #expect(item.sessionMessage == "Push?")
        let failed = try Self.row(#""status":"stopped","programStatus":{"state":"error","message":"529","since":1000}"#)
        #expect(ScheduleCalendarAgenda(response: response, live: failed).items.first?.outcome == .failed)
    }

    @Test("a cost the server doesn't know is in no row, total, night or month, and draws nothing")
    @MainActor
    func unknownCost() throws {
        let unknown = #""status":"ready","mark":null"#
        let response = try Self.answer([unknown, unknown])
        // The list's row says 0 for what it doesn't know.
        let agenda = ScheduleCalendarAgenda(response: response, live: try Self.row(unknown))
        #expect(agenda.items.map(\.outcome) == [.done, .done])
        #expect(agenda.items.allSatisfy { $0.cost == nil })
        let summary = agenda.summary(on: response.now, calendar: Self.calendar)
        #expect(summary.done == 2)
        #expect(summary.cost == nil)
        #expect(agenda.monthMark(on: response.now, calendar: Self.calendar) == .ran(hasFailure: false, needsYou: false, cost: nil))

        var night = response
        for index in night.entries.indices { night.entries[index].at.addTimeInterval(-7 * 3_600) }
        guard case .cluster(let cluster) = ScheduleCalendarAgenda(response: night)
            .rows(on: response.now, now: response.now, calendar: Self.calendar).night.first else {
            Issue.record("The night opens with its cluster")
            return
        }
        #expect(cluster.totalCost == nil)

        for isAccessibilitySize in [false, true] {
            let context = ScheduleCalendarRowContext(
                palette: ThemeID.dark.palette, now: response.now, calendar: Self.calendar, badge: nil, assetCache: nil,
                isAccessibilitySize: isAccessibilitySize, showsTime: true, isNext: false, isWide: true
            )
            let drawn = [
                ScheduleCalendarRowViews.entry(agenda.items[0], context: context),
                ScheduleCalendarRowViews.cluster(cluster, badges: [], context: context),
                ScheduleCalendarRowViews.summary(summary, dayTitle: "Today", isToday: true, context: context),
            ].flatMap(Self.texts)
            #expect(drawn.contains { $0.contains("2 runs done") }, "The rows are drawn")
            #expect(!drawn.contains { $0.contains("$") || $0.contains("so far") }, "\(drawn)")
        }
    }

    @Test("on a server that marks its sessions the calendar's cost wins; without one, the loaded session's unless it is 0")
    func aMarkedServersCost() throws {
        let response = try Self.answer([#""status":"ready","cost":1.25"#, #""status":"ready","mark":null"#])
        let marked = #""status":"ready","mark":null"#
        let kept = ScheduleCalendarAgenda(response: response, live: try Self.row(marked))
        #expect(kept.items.map(\.cost) == [1.25, nil])
        #expect(kept.summary(on: response.now, calendar: Self.calendar).cost == 1.25, "The total holds what is known")
        // The calendar's covers the subagents; the loaded session's doesn't.
        let own = ScheduleCalendarAgenda(response: response, live: try Self.row(marked, cost: 0.5))
        #expect(own.items.map(\.cost) == [1.25, nil])
        let unknown = try Self.answer([marked])
        #expect(ScheduleCalendarAgenda(response: unknown, live: try Self.row(marked, cost: 0.5)).items.first?.cost == 0.5)
        #expect(ScheduleCalendarAgenda(response: unknown, live: try Self.row(marked)).items.first?.cost == nil)
    }

    @Test("an ordinary server's 0 is a cost of nothing, in a run and in the day")
    func anOrdinaryZero() throws {
        let response = try Self.answer([#""status":"ready","cost":0.3"#])
        let agenda = ScheduleCalendarAgenda(response: response, live: try Self.row(#""status":"ready""#))
        #expect(agenda.items.first?.cost == 0)
        #expect(agenda.summary(on: response.now, calendar: Self.calendar).cost == 0)
        #expect(agenda.monthMark(on: response.now, calendar: Self.calendar) == .ran(hasFailure: false, needsYou: false, cost: 0))
    }

    @MainActor
    private static func texts(in view: UIView) -> [String] {
        [(view as? UILabel)?.text].compactMap { $0 } + view.subviews.flatMap(texts)
    }

    @Test("countdowns and durations in their written and spoken forms")
    func words() {
        let calendar = Self.calendar
        let now = Self.date("2026-11-11T16:42:00Z")
        let locale = Locale(identifier: "en_US")
        #expect(ScheduleCalendarText.countdown(to: now.addingTimeInterval(18 * 60), now: now, calendar: calendar, locale: locale) == "in 18m")
        #expect(ScheduleCalendarText.countdown(to: now.addingTimeInterval(125 * 60), now: now, calendar: calendar, locale: locale) == "in 2h 05m")
        let thursday = ScheduleCalendarText.countdown(to: Self.date("2026-11-12T23:00:00Z"), now: now, calendar: calendar, locale: locale)
        #expect(thursday.hasPrefix("Thu") && thursday.contains("3:00"))
        #expect(ScheduleCalendarText.spokenCountdown(to: now.addingTimeInterval(18 * 60), now: now, calendar: calendar, locale: locale) == "in 18 minutes")
        #expect(ScheduleCalendarText.duration(30) == "<1m")
        #expect(ScheduleCalendarText.duration(5 * 3_600 + 12 * 60) == "5h 12m")
        #expect(ScheduleCalendarText.spokenDuration(5 * 3_600 + 12 * 60, calendar: calendar, locale: locale) == "5 hours, 12 minutes")
        let parts = ScheduleCalendarText.timeParts(Self.date("2026-11-11T08:05:00Z"), calendar: calendar, locale: locale)
        #expect(parts.time == "12:05")
        #expect(parts.period == "AM")
    }

    private static func runId(_ row: ScheduleCalendarAgenda.Row) -> String? {
        if case .entry(let item) = row { return item.runId }
        return nil
    }
}
