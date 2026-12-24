import Foundation

/// A calendar entry's state, from the server's facts about its run and session.
///
/// Blocked kinds reuse `SessionStatusKind`, so the calendar and session rows never
/// disagree. Unlike a session row, the calendar shows an outcome whether or not this
/// device has seen it: a calendar is history.
enum ScheduleCalendarOutcome: Hashable, Sendable {
    /// A future occurrence of an active schedule.
    case upcoming
    /// The run exists but its session has not started yet.
    case starting
    /// The run failed to dispatch: no session ran.
    case didNotStart
    /// The server left the run out on purpose, and says why: not a failure.
    case skipped
    case running
    /// Blocked on the person: `.needsApproval`, `.question`, or `.signIn`.
    case needsYou(SessionStatusKind)
    case failed
    case done
    /// A prompt delivered into an existing session. That session's state and cost belong to
    /// everything sent into it, so the run says only that it was sent.
    case sent
    /// A run in a state this app version does not know (a newer server's): drawn neutral,
    /// with no claim about how it went.
    case other

    var label: String {
        switch self {
        case .upcoming: String(localized: "Upcoming")
        case .starting: String(localized: "Starting")
        case .didNotStart: String(localized: "Didn't start")
        case .skipped: String(localized: "Skipped")
        case .running: String(localized: "Running")
        case .needsYou: String(localized: "Needs you")
        case .failed: String(localized: "Failed")
        case .done: String(localized: "Done")
        case .sent: String(localized: "Sent")
        case .other: String(localized: "Unknown")
        }
    }

    /// Spoken: a blocked run says what it waits on ("Question").
    var spokenLabel: String {
        if case .needsYou(let kind) = self { return "\(label), \(kind.label)" }
        return label
    }

    /// Settled and fine: folds into a night cluster or a quiet one-line row.
    var isClean: Bool { self == .done || self == .sent }

    var isFailure: Bool { self == .failed || self == .didNotStart }

    var isNeedsYou: Bool {
        if case .needsYou = self { return true }
        return false
    }

    var isActive: Bool { self == .running || self == .starting }

    /// Not ended yet: under way, or waiting on the person.
    var isOpen: Bool { isActive || isNeedsYou }

    /// The run is over or in progress: it has a session to open, or a reason it has none.
    var isPast: Bool { self != .upcoming }

    /// Something ran, or was to and failed: what a day's marks speak for.
    var ran: Bool { isPast && self != .skipped }

    /// A run's outcome. A new-session run reads its own session; a run that sent into an
    /// existing session never does, or every past send would turn Running whenever that
    /// session is busy. `session` is what its own session says of it
    /// (`ScheduleCalendarAgenda.SessionState`).
    static func resolve(
        run: ScheduleCalendarRun?,
        session: ScheduleCalendarOutcome?,
        sendsIntoExistingSession: Bool
    ) -> ScheduleCalendarOutcome {
        guard let run else { return .upcoming }
        if run.skipped { return .skipped }
        guard let status = run.status else { return .other }
        if status == .failed { return .didNotStart }
        if sendsIntoExistingSession { return status == .completed ? .sent : .starting }
        return session ?? (status == .completed ? .done : .starting)
    }

    /// What one copy of a run's own session says: the server's mark where it sends one, as the
    /// session lists go by it, else its program status.
    fileprivate static func resolve(session: ScheduleCalendarAgenda.SessionFacts) -> ScheduleCalendarOutcome {
        let kind: SessionStatusKind? = if let standing = session.standing {
            SessionStatusKind.resolve(standing: standing, status: session.status)
        } else {
            session.programStatus.flatMap {
                // Unseen on purpose: done and error stay what they were.
                SessionStatusKind.resolve(programStatus: $0, isStopped: session.status == .stopped, seenAt: nil)
            }
        }
        switch kind {
        case .working:
            return .running
        case .needsApproval, .question, .signIn:
            return .needsYou(kind ?? .question)
        case .error:
            return .failed
        case .done, .idle, .stopped:
            return .done
        case nil:
            switch session.status {
            case .starting, .busy: return .running
            case .error: return .failed
            case .ready, .stopping, .stopped, .unknown: return .done
            }
        }
    }
}

/// One day of the calendar: the night band, the day's rows, and the "now" line, built
/// from the server's answer for a range. Pure, so every width shares it.
struct ScheduleCalendarAgenda: Sendable {
    /// What a session says now. The server's answer, or the app's live copy of it.
    struct SessionFacts: Equatable, Sendable {
        var status: SessionStatus
        var programStatus: ProgramStatus?
        /// The server's mark, which stands over `programStatus`; nil where it sends none.
        var standing: SessionStanding?

        init(_ session: ScheduleCalendarSession) {
            status = session.status
            programStatus = session.programStatus
            standing = session.standing
        }

        init(_ session: Session) {
            status = session.status
            programStatus = session.programStatus
            standing = session.standing
        }

        /// What the session says, for the outcomes that show it: failed and needs you.
        fileprivate func message(for outcome: ScheduleCalendarOutcome) -> String? {
            guard outcome == .failed || outcome.isNeedsYou,
                  let message = (standing.map(\.reason) ?? programStatus?.message)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !message.isEmpty else { return nil }
            return message
        }
    }

    /// How a run went by its own session, else by its own error, for every screen that shows one.
    struct SessionState: Hashable, Sendable {
        let outcome: ScheduleCalendarOutcome
        /// What the session says of it (`SessionFacts.message`); nil where only the run's error does.
        let message: String?

        /// `loaded` is the app's copy of the session, `calendar` the calendar's own facts of the
        /// run; nil when neither is known. The loaded copy is newer, so it wins, except that a
        /// mark which only reads Done doesn't undo a problem the calendar knows: a run can fail
        /// though its session didn't (stopped at its time limit), and an empty mark says only
        /// that nothing is unread. An unread answer does settle a question.
        ///
        /// `runError` is the run's own error. A run whose session the calendar says nothing of (put
        /// away, or gone) failed if it has one, and the calendar then knows that.
        ///
        /// `unchangedSinceRead`: the loaded copy is what it was before the calendar was read, so on a
        /// server that marks its sessions the calendar is the newer one. Then a run it says is over is
        /// over, whatever the copy says: one can stay behind at Working when an answer that was on its
        /// way lands after the end. A server without marks answers from what it saved, which can be
        /// older than what it told the app.
        init?(loaded: SessionFacts?, calendar: SessionFacts?, runError: String?, unchangedSinceRead: Bool = false) {
            let known = calendar.map { SessionState($0) }
                ?? (runError?.isEmpty == false ? SessionState(outcome: .failed) : nil)
            guard let loaded else {
                guard let known else { return nil }
                self = known
                return
            }
            let now = SessionState(loaded)
            if unchangedSinceRead, loaded.standing != nil, now.outcome.isOpen, let known, !known.outcome.isOpen {
                self = known
            } else if let standing = loaded.standing, now.outcome == .done, let known,
               known.outcome.isFailure || (known.outcome.isNeedsYou && standing.mark == nil) {
                self = known
            } else {
                self = now
            }
        }

        init(outcome: ScheduleCalendarOutcome, message: String? = nil) {
            self.outcome = outcome
            self.message = message
        }

        private init(_ facts: SessionFacts) {
            outcome = .resolve(session: facts)
            message = facts.message(for: outcome)
        }
    }

    /// What each of `sessions` says, by id: kept from before the calendar is read, to tell later which
    /// of the two is newer (`SessionState`).
    static func facts(of sessions: [Session]) -> [String: SessionFacts] {
        Dictionary(sessions.map { ($0.id, SessionFacts($0)) }, uniquingKeysWith: { first, _ in first })
    }

    /// The sessions a run's session launched, and theirs: the server's list, each patched with
    /// the app's live copy. Equal lists hash alike by their ids.
    struct Subagents: Hashable, Sendable {
        let sessions: [Session]

        var isEmpty: Bool { sessions.isEmpty }
        var cost: Double { sessions.reduce(0) { $0 + $1.cost } }

        func hash(into hasher: inout Hasher) {
            hasher.combine(sessions.map(\.id))
        }
    }

    /// One run or upcoming occurrence, ready to draw.
    struct Item: Hashable, Sendable, Identifiable {
        /// `<scheduleId>.<slotKey>`: unique within one answer.
        let id: String
        let scheduleId: String
        let slotKey: String
        let at: Date
        let name: String
        let outcome: ScheduleCalendarOutcome
        let runId: String?
        let sessionId: String?
        /// Its session was put away and can be brought back: no session to open until then.
        let archivedSessionId: String?
        let workspaceId: String
        /// The saved Agent the schedule launches, if any.
        let agentId: String?
        let model: String?
        /// What the run cost: its session's cost and its subagents'. Nil before a session
        /// exists, where the server doesn't know the session's cost, and for a run sent into an
        /// existing session (that session's cost is not this run's). Every total (a night
        /// cluster, the day) adds these.
        let cost: Double?
        /// What the run's session launched; empty for a run sent into an existing session.
        let subagents: Subagents
        /// When the run's work began: the run's start, else its creation.
        let startedAt: Date?
        /// When the run's own session last settled.
        let settledAt: Date?
        /// The run's own error: why it never started, was skipped, or failed where its session
        /// doesn't say.
        let runError: String?
        /// The session's one line for a failed run (its error) or a blocked one (what it
        /// asks). Never a prompt or model output (`ProgramStatus.message`).
        let sessionMessage: String?
        let trigger: AgentScheduleTrigger
        let sendsIntoExistingSession: Bool

        /// Whether a tap opens its session, there or put away.
        var opensSession: Bool { sessionId != nil || archivedSessionId != nil }

        /// How long the run took, for a settled one; how long it has run, for a running one.
        func duration(now: Date) -> TimeInterval? {
            guard let startedAt else { return nil }
            switch outcome {
            case .running, .starting: return max(0, now.timeIntervalSince(startedAt))
            case .done, .failed:
                return settledAt.map { max(0, $0.timeIntervalSince(startedAt)) }
            case .needsYou, .didNotStart, .skipped, .upcoming, .sent, .other: return nil
            }
        }
    }

    /// Clean night runs folded into one row; expands in place.
    struct Cluster: Hashable, Sendable, Identifiable {
        /// `cluster.<day>`.
        let id: String
        let items: [Item]
        /// A future night's occurrences rather than finished runs.
        let isUpcoming: Bool
        let isExpanded: Bool
        /// `ScheduleCalendarAgenda.totalCost(of:)` its items.
        let totalCost: Double?
    }

    enum Row: Hashable, Sendable {
        case entry(Item)
        case cluster(Cluster)
        /// A timed event from this device's calendar, at its place on the day: its start, or
        /// the day's start for one that began before it.
        case event(ScheduleCalendarEvent, at: Date)
        /// The current time, on today only. Not an accessibility element.
        case now(Date)
    }

    struct Summary: Hashable, Sendable {
        var done = 0
        var running = 0
        var failed = 0
        var needsYou = 0
        var upcoming = 0
        /// Nil when the server knows none of the runs' costs: nothing to show.
        var cost: Double?
        /// Something ran or is running: the day has outcomes to show.
        var hasRuns: Bool { done + running + failed + needsYou > 0 }
        var isEmpty: Bool { !hasRuns && upcoming == 0 }
    }

    /// One day's mark in the week strip.
    struct DayHealth: Hashable, Sendable {
        var hasFailure = false
        var needsYou = false
        /// Something ran that day.
        var ran = false
        /// Something is still to run that day.
        var hasUpcoming = false
    }

    /// The night band: midnight to 6 AM.
    static let nightBandEndHour = 6

    let items: [Item]
    let schedules: [String: ScheduleCalendarSchedule]
    /// Every cost the server sends is one it knows. False where it marks its sessions or leaves
    /// a run's cost out: there a session row's 0 means "not known".
    private let knowsCosts: Bool

    /// `live` is the app's copy of the sessions the answer names, runs' sessions and their
    /// subagents alike: running and blocked changes arrive there before the next fetch, so
    /// it wins over the answer, but for what `SessionState` and a marking server's costs keep.
    /// `asRead` is what the app's sessions said before the answer was asked for (`facts(of:)`).
    init(response: ScheduleCalendarResponse, live: [String: Session] = [:], asRead: [String: SessionFacts] = [:]) {
        let schedules = Dictionary(response.schedules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.schedules = schedules
        let knowsCosts = !live.values.contains { $0.standing != nil } && !response.entries.contains { entry in
            guard let session = entry.run?.session else { return false }
            return session.cost == nil || session.standing != nil || session.descendants.contains { $0.standing != nil }
        }
        self.knowsCosts = knowsCosts
        var seen = Set<String>()
        items = response.entries.compactMap { entry in
            guard let schedule = schedules[entry.scheduleId], seen.insert(entry.key).inserted else { return nil }
            let run = entry.run
            let existing = schedule.action.type == .existingSession
            // An existing session's facts cover everything sent into it, not this run.
            let served = existing ? nil : run?.session
            let row = served.flatMap { live[$0.id] }
            let loaded = row.map { SessionFacts($0) }
            let session = SessionState(
                loaded: loaded, calendar: served.map { SessionFacts($0) },
                runError: existing ? nil : run?.error,
                unchangedSinceRead: loaded != nil && served.flatMap { asRead[$0.id] } == loaded
            )
            let subagents = Subagents(sessions: (served?.descendants ?? []).map { listed in
                guard var row = live[listed.id] else { return listed }
                if row.cost == 0, !knowsCosts { row.cost = listed.cost }
                return row
            })
            // A server that marks its sessions counts the subagents in the cost it gives here, so
            // that wins over the session row's.
            let ownCost = knowsCosts
                ? row?.cost ?? served?.cost
                : served?.cost ?? row.flatMap { $0.cost == 0 ? nil : $0.cost }
            let outcome = ScheduleCalendarOutcome.resolve(
                run: run, session: session?.outcome, sendsIntoExistingSession: existing
            )
            return Item(
                id: entry.key,
                scheduleId: entry.scheduleId,
                slotKey: entry.slotKey,
                at: entry.at,
                name: schedule.name,
                outcome: outcome,
                runId: run?.id,
                sessionId: run?.session?.id,
                archivedSessionId: run?.archivedSessionId,
                workspaceId: run?.session?.workspaceId ?? schedule.action.workspaceId,
                agentId: schedule.action.agentId,
                model: run?.session?.model ?? schedule.model,
                cost: ownCost.map { $0 + subagents.cost },
                subagents: subagents,
                startedAt: run.map { $0.startedAt ?? $0.createdAt },
                settledAt: existing ? nil : run?.session?.settledAt,
                runError: run?.error,
                sessionMessage: outcome == session?.outcome ? session?.message : nil,
                trigger: schedule.trigger,
                sendsIntoExistingSession: existing
            )
        }.sorted { $0.at != $1.at ? $0.at < $1.at : $0.id < $1.id }
    }

    /// What `items` cost together, by the costs the server knows; nil when it knows none of them.
    func totalCost(of items: [Item]) -> Double? {
        let known = items.compactMap(\.cost)
        return known.isEmpty && !knowsCosts ? nil : known.reduce(0, +)
    }

    /// The items whose time falls on `day`'s calendar day.
    func items(on day: Date, calendar: Calendar) -> [Item] {
        let start = calendar.startOfDay(for: day)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return [] }
        return items.filter { $0.at >= start && $0.at < end }
    }

    /// `day`'s rows: the night band (clean runs folded into one cluster when there are
    /// two or more), then the rest by time, with the now line on today. `events` are the
    /// day's timed calendar events (`ScheduleCalendarEvent.on`), merged in by time; they
    /// never fold.
    func rows(
        on day: Date,
        now: Date,
        calendar: Calendar,
        expandedClusters: Set<String> = [],
        events: [ScheduleCalendarEvent] = []
    ) -> (night: [Row], day: [Row]) {
        let start = calendar.startOfDay(for: day)
        let bandEnd = calendar.date(bySettingHour: Self.nightBandEndHour, minute: 0, second: 0, of: start) ?? start
        let dayItems = items(on: day, calendar: calendar)
        let isToday = calendar.isDate(day, inSameDayAs: now)
        let isFuture = start > now
        let nightItems = dayItems.filter { $0.at < bandEnd }
        let later = dayItems.filter { $0.at >= bandEnd }

        // Clean runs fold; on a future night every occurrence does. Problems, running,
        // and starting runs always break out at their time.
        let folds: (Item) -> Bool = { isFuture ? $0.outcome == .upcoming : $0.outcome.isClean }
        let folded = nightItems.filter(folds)
        var night: [Row]
        if folded.count >= 2, let first = folded.first {
            let id = "cluster.\(Self.dayKey(day, calendar: calendar))"
            let expanded = expandedClusters.contains(id)
            let cluster = Cluster(
                id: id, items: folded, isUpcoming: isFuture, isExpanded: expanded, totalCost: totalCost(of: folded)
            )
            // The cluster sits at its first run's time; expanded, its runs follow it as one
            // group, and the runs that broke out keep their places before or after it.
            let rest = nightItems.filter { !folds($0) }
            night = rest.filter { $0.at < first.at }.map { Row.entry($0) }
                + [.cluster(cluster)]
                + (expanded ? folded.map { Row.entry($0) } : [])
                + rest.filter { $0.at >= first.at }.map { Row.entry($0) }
        } else {
            night = nightItems.map { .entry($0) }
        }
        var dayRows = later.map { Row.entry($0) }
        let nightEvents = events.filter { $0.placement(on: day, calendar: calendar) < bandEnd }
        night = Self.merging(nightEvents, into: night, day: day, calendar: calendar)
        dayRows = Self.merging(events.filter { !nightEvents.contains($0) }, into: dayRows, day: day, calendar: calendar)

        if isToday {
            if now < bandEnd {
                night = Self.inserting(now: now, into: night)
            } else {
                dayRows = Self.inserting(now: now, into: dayRows)
            }
        }
        return (night, dayRows)
    }

    /// The now line goes before the first row that is still to come.
    private static func inserting(now: Date, into rows: [Row]) -> [Row] {
        var rows = rows
        let index = rows.firstIndex { row in
            switch row {
            case .entry(let item): item.at > now
            case .cluster(let cluster): (cluster.items.first?.at ?? .distantPast) > now
            case .event(_, let at): at > now
            case .now: false
            }
        } ?? rows.endIndex
        rows.insert(.now(now), at: index)
        return rows
    }

    /// `day`'s counts and spend. A skipped run, or one in a state this version does not know,
    /// counts nowhere.
    func summary(on day: Date, calendar: Calendar) -> Summary {
        let items = items(on: day, calendar: calendar)
        var summary = Summary(cost: totalCost(of: items))
        for item in items {
            switch item.outcome {
            case .upcoming: summary.upcoming += 1
            case .running, .starting: summary.running += 1
            case .failed, .didNotStart: summary.failed += 1
            case .needsYou: summary.needsYou += 1
            case .done, .sent: summary.done += 1
            case .skipped, .other: break
            }
        }
        return summary
    }

    /// The schedules whose later runs the server left out (`upcomingTruncated`) from `day`
    /// on: the names for the day's "more runs not shown" line. A truncated schedule's list
    /// stops at its last listed occurrence, so the line shows on that day and after it.
    func truncatedSchedules(on day: Date, now: Date, calendar: Calendar) -> [String] {
        let start = calendar.startOfDay(for: day)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start), end > now else { return [] }
        return schedules.values.filter { schedule in
            guard schedule.upcomingTruncated else { return false }
            let last = items.last { $0.scheduleId == schedule.id && $0.outcome == .upcoming }
            return (last?.at ?? now) < end
        }.map(\.name).sorted()
    }

    func health(on day: Date, calendar: Calendar) -> DayHealth {
        var health = DayHealth()
        for item in items(on: day, calendar: calendar) {
            health.hasFailure = health.hasFailure || item.outcome.isFailure
            health.needsYou = health.needsYou || item.outcome.isNeedsYou
            health.ran = health.ran || item.outcome.ran
            health.hasUpcoming = health.hasUpcoming || item.outcome == .upcoming
        }
        return health
    }

    /// A day's mark in Month, where ten daily routines make every day look alike, so it
    /// shows only the exceptions.
    enum MonthMark: Hashable, Sendable {
        /// Something ran: how it went and what it cost, nil when the server doesn't know.
        case ran(hasFailure: Bool, needsYou: Bool, cost: Double?)
        /// Still to come, and something that does not run most days falls on it: a weekly
        /// review, a monthly check, a one-time run.
        case occasion
    }

    /// `day`'s Month mark; nil for a day with nothing worth marking.
    func monthMark(on day: Date, calendar: Calendar) -> MonthMark? {
        let items = items(on: day, calendar: calendar)
        let ran = items.filter(\.outcome.ran)
        if !ran.isEmpty {
            return .ran(
                hasFailure: ran.contains { $0.outcome.isFailure },
                needsYou: ran.contains { $0.outcome.isNeedsYou },
                cost: totalCost(of: ran)
            )
        }
        let occasion = items.contains { $0.outcome == .upcoming && !$0.trigger.runsMostDays }
        return occasion ? .occasion : nil
    }

    /// The schedule's latest outcomes before `now`, oldest first: the menu preview's row.
    func recentOutcomes(of scheduleId: String, before now: Date, limit: Int = 7) -> [ScheduleCalendarOutcome] {
        Array(items.filter { $0.scheduleId == scheduleId && $0.outcome.isPast && $0.at <= now }
            .suffix(limit).map(\.outcome))
    }

    /// The schedule's latest run whose session opens, put away or not, for "Last Run's Session".
    func lastSession(of scheduleId: String, before now: Date) -> Item? {
        items.last { $0.scheduleId == scheduleId && $0.opensSession && $0.at <= now }
    }

    /// When the next occurrence still to come is due. Every occurrence at that time is
    /// next, and each one's countdown is bold.
    func nextUpcomingTime(after now: Date) -> Date? {
        items.first { $0.outcome == .upcoming && $0.at > now }?.at
    }

    /// `2026-11-11` in `calendar`'s zone: a day's stable identifier.
    static func dayKey(_ day: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// Times the calendar writes: countdowns, durations, and their spoken forms.
enum ScheduleCalendarText {
    /// "in 18m", "in 2h 05m"; a day or more away, the weekday and time ("Thu 7:00 AM");
    /// a week or more, the date ("Dec 1").
    static func countdown(to date: Date, now: Date, calendar: Calendar, locale: Locale = .current) -> String {
        let minutes = max(0, Int(ceil(date.timeIntervalSince(now) / 60)))
        if minutes < 1 { return String(localized: "now") }
        if minutes < 60 { return String(localized: "in \(minutes)m") }
        if minutes < 24 * 60 {
            return String(localized: "in \(minutes / 60)h \(String(format: "%02d", minutes % 60))m")
        }
        return format(date, template: minutes < 6 * 24 * 60 ? "EEEjmm" : "MMMd", calendar: calendar, locale: locale)
    }

    /// When a run comes next, under a heading that already names its day: "in 18m" within
    /// the hour, the time today or tomorrow ("5:00 PM"), the weekday and time within the
    /// week ("Thu 7:00 AM"), else the date ("Dec 1").
    static func nextRun(_ date: Date, now: Date, calendar: Calendar, locale: Locale = .current) -> String {
        if date.timeIntervalSince(now) < 3_600 { return countdown(to: date, now: now, calendar: calendar, locale: locale) }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        if days <= 1 { return format(date, template: "jmm", calendar: calendar, locale: locale) }
        return format(date, template: days < 7 ? "EEEjmm" : "MMMd", calendar: calendar, locale: locale)
    }

    /// When a run ran, as short as its distance allows: "7:00 AM" today, "Yesterday",
    /// "Mon" within the week, else "Nov 3".
    static func past(_ date: Date, now: Date, calendar: Calendar, locale: Locale = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return format(date, template: "jmm", calendar: calendar, locale: locale) }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days == 1 { return String(localized: "Yesterday") }
        return format(date, template: days < 7 ? "EEE" : "MMMd", calendar: calendar, locale: locale)
    }

    private static func format(_ date: Date, template: String, calendar: Calendar, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }

    /// "in 18 minutes", "in 2 hours, 5 minutes".
    static func spokenCountdown(to date: Date, now: Date, calendar: Calendar, locale: Locale = .current) -> String {
        let minutes = max(0, Int(ceil(date.timeIntervalSince(now) / 60)))
        if minutes < 1 { return String(localized: "now") }
        if minutes >= 24 * 60 { return countdown(to: date, now: now, calendar: calendar, locale: locale) }
        return String(localized: "in \(spokenDuration(TimeInterval(minutes * 60), calendar: calendar, locale: locale))")
    }

    /// "<1m", "2m", "1h 05m".
    static func duration(_ interval: TimeInterval) -> String {
        let minutes = Int(interval / 60)
        if minutes < 1 { return "<1m" }
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h \(String(format: "%02d", minutes % 60))m"
    }

    /// "5 hours, 12 minutes"; "less than a minute".
    static func spokenDuration(_ interval: TimeInterval, calendar: Calendar, locale: Locale = .current) -> String {
        guard interval >= 60 else { return String(localized: "less than a minute") }
        let formatter = DateComponentsFormatter()
        var formatterCalendar = calendar
        formatterCalendar.locale = locale
        formatter.calendar = formatterCalendar
        formatter.unitsStyle = .full
        formatter.allowedUnits = interval >= 3_600 ? [.hour, .minute] : [.minute]
        return formatter.string(from: (interval / 60).rounded(.down) * 60) ?? duration(interval)
    }

    /// "8:42" and "AM" apart, for the time column; one string in a 24-hour locale.
    static func timeParts(_ date: Date, calendar: Calendar, locale: Locale = .current) -> (time: String, period: String?) {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate("jmm")
        let full = formatter.string(from: date)
        let symbols = [formatter.amSymbol ?? "AM", formatter.pmSymbol ?? "PM"]
        for symbol in symbols where full.contains(symbol) {
            let time = full.replacingOccurrences(of: symbol, with: "").trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\u{202F}")))
            return (time, symbol)
        }
        return (full, nil)
    }
}
