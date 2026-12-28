import Foundation
import Testing
@testable import Oppi

/// What the list says of each schedule from the calendar's answer in
/// `protocol/schedule-calendar.json` (now Wed Nov 11 2026, 8:42 AM Pacific): its next run, its
/// latest run, and the group it sits in.
@Suite("Schedule list overview")
struct ScheduleListOverviewTests {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .gmt
        return calendar
    }

    private static func response() throws -> ScheduleCalendarResponse {
        struct Fixture: Decodable { let body: ScheduleCalendarResponse }
        return try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("schedule-calendar.json")).body
    }

    @Test("the next run is the first still to come; the last is the latest at or before now")
    func nextAndLast() throws {
        let response = try Self.response()
        let overview = ScheduleListOverview(agenda: ScheduleCalendarAgenda(response: response), now: response.now)
        let nashi = try #require(overview.facts["nashi917"])
        let upcoming = ScheduleCalendarAgenda(response: response).items.filter { $0.scheduleId == "nashi917" && $0.outcome == .upcoming }
        #expect(nashi.next == upcoming.first?.at)
        #expect(nashi.last?.outcome == .starting, "The Run Now still starting is its latest run")
        let digest = try #require(overview.facts["digest07"])
        #expect(digest.last?.outcome == .failed)
        #expect(digest.last?.cost == 1.35)
        #expect(digest.next == nil, "Nothing of the digest's is still to come in the range")
    }

    @Test("a run cut at its time limit is the last run as Failed, though its loaded session has an empty mark or an unread answer",
          arguments: ["null", #""unread""#])
    func aCutRunIsTheLastRun(mark: String) throws {
        let response = try Self.response()
        let sessionId = try #require(response.entries.last { $0.scheduleId == "digest07" && $0.run != nil }?.run?.session?.id)
        let row = try JSONDecoder().decode(SessionSummary.self, from: Data("""
        {"id":"\(sessionId)","status":"ready","createdAt":1000,"lastActivity":2000,"messageCount":1,
         "tokens":{"input":0,"output":0},"cost":0,"mark":\(mark)}
        """.utf8))
        let agenda = ScheduleCalendarAgenda(response: response, live: [sessionId: row.session])
        let last = ScheduleListOverview(agenda: agenda, now: response.now).facts["digest07"]?.last
        #expect(last?.outcome == .failed)
        #expect(last?.sessionMessage != nil)
        #expect(last?.cost == 1.35)
    }

    @Test("a run that waits, works or starts stays the last run over the ones skipped after it; a newer run that ran wins",
          arguments: [3_600.0, 86_400])
    func anOpenRunStandsOverSkippedOnes(interval: TimeInterval) throws {
        let question = #""status":"completed","session":{"id":"s","status":"ready","programStatus":{"state":"blocked","kind":"question","since":1000}}"#
        let working = #""status":"completed","session":{"id":"s","status":"busy","programStatus":{"state":"working","since":1000}}"#
        let done = #""status":"completed","session":{"id":"s","status":"ready","programStatus":{"state":"done","since":1000}}"#
        let failed = #""status":"failed","error":"No model""#
        let skipped = #""status":"failed","skipped":true,"error":"Skipped: the run before waits for your answer""#
        /// The last run of a schedule whose runs came `interval` apart, the latest one just now.
        func last(_ runs: [String]) throws -> ScheduleCalendarAgenda.Item? {
            var response = try Self.response()
            let now = response.now
            response.entries = try runs.enumerated().map { index, fields in
                let at = Int((now.timeIntervalSince1970 - Double(runs.count - 1 - index) * interval) * 1_000)
                return try JSONDecoder().decode(ScheduleCalendarEntry.self, from: Data("""
                {"scheduleId":"nashi917","slotKey":"cron:\(at)","at":\(at),
                 "run":{"id":"run-\(index)","kind":"due","createdAt":\(at),\(fields)}}
                """.utf8))
            }
            return ScheduleListOverview(agenda: ScheduleCalendarAgenda(response: response), now: now).facts["nashi917"]?.last
        }
        let waits = try last([done, question, skipped, skipped])
        #expect(waits?.runId == "run-1" && waits?.outcome == .needsYou(.question))
        #expect(try last([working, skipped])?.outcome == .running)
        #expect(try last([#""status":"claimed""#, skipped])?.outcome == .starting)
        #expect(try last([question, skipped, done])?.outcome == .done)
        #expect(try last([question, skipped, failed])?.outcome == .didNotStart)
        #expect(try last([done, skipped])?.outcome == .skipped)
        #expect(try last([question, done, skipped])?.outcome == .skipped)
    }

    @Test(arguments: [
        (0.25, ScheduleListOverview.Group.today),
        (15.0, .today),
        (16.5, .tomorrow),
        (24 * 2.0, .thisWeek),
        (24 * 7.5, .later),
    ])
    func groupsByDayOfNextRun(hoursAhead: Double, expected: ScheduleListOverview.Group) throws {
        let now = try Self.response().now
        #expect(ScheduleListOverview.group(next: now.addingTimeInterval(hoursAhead * 3_600), now: now, calendar: Self.calendar) == expected)
    }

    @Test("groups run in order, each by next run, then by name; no next run is Not Scheduled")
    func ordering() throws {
        let response = try Self.response()
        let now = response.now
        let overview = ScheduleListOverview(agenda: ScheduleCalendarAgenda(response: response), now: now)
        let ids = response.schedules.map { (id: $0.id, name: $0.name) }
        let grouped = overview.grouped(ids, now: now, calendar: Self.calendar)
        #expect(grouped.map(\.0) == grouped.map(\.0).sorted())
        let notScheduled = grouped.first { $0.0 == .notScheduled }?.1 ?? []
        #expect(notScheduled.contains("digest07"))
        for (_, members) in grouped where members.count > 1 {
            let nexts = members.compactMap { overview.facts[$0]?.next }
            #expect(nexts == nexts.sorted())
        }
    }
}
