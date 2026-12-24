import Foundation

/// What the app's sessions tell a Schedules screen about the runs it lists: when the calendar's
/// answer is out of date. The list and the calendar share it, so both follow by one rule.
struct ScheduleSessionWatch {
    /// The answer's runs whose loaded sessions were working or waiting when last told, by session.
    private var open: [String: ScheduleCalendarOutcome] = [:]
    /// The sessions that started after an answer and were asked about: once each, so an answer
    /// without their run doesn't ask again.
    private var asked: Set<String> = []

    /// The screen reads again anyway: what was open before says nothing.
    mutating func reset() { open = [:] }

    /// Whether `response` should be read again: a working or waiting session of its runs changed,
    /// and the calendar may know more of how it ended (cut at its time limit); or a session started
    /// after it in a workspace where a schedule runs (one of its own, or `workspaces`). No session
    /// says that it is a run, so any may be one.
    mutating func asksForRead(
        _ sessions: [Session],
        response: ScheduleCalendarResponse,
        workspaces: Set<String> = []
    ) -> Bool {
        let launching = response.schedules.filter { $0.action.type == .newSession }
        let launchingIds = Set(launching.map(\.id))
        let workspaces = workspaces.union(launching.map(\.action.workspaceId))
        let listed = Set(response.entries.compactMap { launchingIds.contains($0.scheduleId) ? $0.run?.session?.id : nil })
        var nowOpen: [String: ScheduleCalendarOutcome] = [:]
        var asks = false
        for session in sessions {
            if listed.contains(session.id) {
                let outcome = ScheduleCalendarAgenda.SessionState(loaded: .init(session), calendar: nil, runError: nil)?.outcome
                if let outcome, outcome.isOpen { nowOpen[session.id] = outcome }
                if let before = open[session.id], before != outcome { asks = true }
            } else if session.createdAt > response.now, session.parentSessionId == nil,
                      let workspace = session.workspaceId, workspaces.contains(workspace),
                      asked.insert(session.id).inserted {
                asks = true
            }
        }
        open = nowOpen
        return asks
    }
}

extension ScheduleCalendarResponse {
    /// Whether the server still owes a run: an occurrence that came due with no run yet (it is listed
    /// only while the server's runner can still record it), or a run whose dispatch has not finished.
    func owesRun(serverNow: Date) -> Bool {
        entries.contains { entry in
            guard let run = entry.run else { return entry.at <= serverNow }
            switch run.status {
            case .pending, .claimed, .running: return true
            case .completed, .failed, nil: return false
            }
        }
    }
}
