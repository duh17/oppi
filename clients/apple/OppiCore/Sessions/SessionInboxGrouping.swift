import Foundation

struct SessionInboxStoppedDayGroup<Item>: Identifiable {
    let day: Date
    let items: [Item]

    var id: String { SessionInboxStoppedDayPolicy.groupID(for: day) }
}

/// Calendar-day window and labels for recent stopped groups, in All Sessions
/// and in a workspace's list.
///
/// Both show stopped sessions from the three most recent calendar days,
/// starting at local midnight. Today's group starts expanded; earlier days
/// start collapsed. All Sessions omits stopped incognito sessions because they
/// have no resumable history.
struct SessionInboxStoppedDayPolicy {
    static let visibleDayCount = 3

    static func includesStoppedSession(_ session: Session) -> Bool {
        session.ephemeral != true
    }

    static func visibleRangeStart(now: Date, calendar: Calendar, dayCount: Int = visibleDayCount) -> Date {
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(dayCount - 1), to: today) ?? today
    }

    /// Day groups for items at or after `rangeStart` (a local midnight, from
    /// `visibleRangeStart`), newest day first, keeping input order within a day.
    static func groups<Item>(
        _ items: [Item],
        rangeStart: Date,
        calendar: Calendar,
        activityDate: (Item) -> Date
    ) -> [SessionInboxStoppedDayGroup<Item>] {
        var itemsByDay: [Date: [Item]] = [:]
        itemsByDay.reserveCapacity(visibleDayCount)

        for item in items {
            let date = activityDate(item)
            if date < rangeStart { continue }
            let day = calendar.startOfDay(for: date)
            itemsByDay[day, default: []].append(item)
        }

        return itemsByDay.keys.sorted(by: >).map { day in
            SessionInboxStoppedDayGroup(day: day, items: itemsByDay[day] ?? [])
        }
    }

    static func groupID(for day: Date) -> String {
        "stopped-day-\(Int(day.timeIntervalSince1970))"
    }

    static func title(for day: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) {
            return "Today"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)),
           calendar.isDate(day, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        return day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    static func isExpandedByDefault(day: Date, now: Date, calendar: Calendar) -> Bool {
        calendar.isDate(day, inSameDayAs: now)
    }
}

enum SessionInboxSectionTitle {
    static let yourTurn = "Your Turn"
    static let working = "Working"
    /// The one list of a server that marks its sessions.
    static let sessions = "Sessions"

    static func stopped(day: Date, now: Date, calendar: Calendar) -> String {
        "Stopped · \(SessionInboxStoppedDayPolicy.title(for: day, now: now, calendar: calendar))"
    }
}

struct SessionInboxSections<Item> {
    var yourTurn: [Item]
    var working: [Item]
    var stoppedGroups: [SessionInboxStoppedDayGroup<Item>]

    var isEmpty: Bool {
        yourTurn.isEmpty && working.isEmpty && stoppedGroups.isEmpty
    }
}

/// Your Turn, Working, and every stopped item, each sorted. Both lists group
/// recent stopped items by `SessionInboxStoppedDayPolicy`; a workspace adds its
/// local Pi sessions to those days.
struct SessionListSplit<Item> {
    var yourTurn: [Item]
    var working: [Item]
    /// Most recent first.
    var stopped: [Item]
}

/// Shared session-list sectioning for iOS and Mac lists.
enum SessionInboxGrouping {
    /// The one list of a server that marks its sessions, as its project pages order them: those with a
    /// mark above the rest, each group by what was used last.
    static func marked<Item>(_ items: [Item], session: (Item) -> Session) -> [Item] {
        items
            .map { item in
                let session = session(item)
                let isMarked = SessionStatusKind.resolve(session: session, seenAt: nil).mark != nil
                return (item: item, isMarked: isMarked, session: session)
            }
            .sorted { lhs, rhs in
                if lhs.isMarked != rhs.isMarked { return lhs.isMarked }
                if lhs.session.lastActivity != rhs.session.lastActivity { return lhs.session.lastActivity > rhs.session.lastActivity }
                return lhs.session.id < rhs.session.id
            }
            .map(\.item)
    }

    static func make<Item>(
        items: [Item],
        now: Date,
        calendar: Calendar,
        session: (Item) -> Session,
        attention: (Item) -> SessionListAttentionCounts,
        sectionKind: ((Item) -> SessionListActiveSectionKind?)? = nil,
        yourTurnOrder: ((Item) -> SessionYourTurnOrder)? = nil
    ) -> SessionInboxSections<Item> {
        let split = split(
            items: items,
            session: session,
            attention: attention,
            sectionKind: sectionKind,
            yourTurnOrder: yourTurnOrder
        )
        return SessionInboxSections(
            yourTurn: split.yourTurn,
            working: split.working,
            stoppedGroups: SessionInboxStoppedDayPolicy.groups(
                split.stopped.filter { SessionInboxStoppedDayPolicy.includesStoppedSession(session($0)) },
                rangeStart: SessionInboxStoppedDayPolicy.visibleRangeStart(now: now, calendar: calendar),
                calendar: calendar,
                activityDate: { session($0).lastActivity }
            )
        )
    }

    static func split<Item>(
        items: [Item],
        session: (Item) -> Session,
        attention: (Item) -> SessionListAttentionCounts,
        sectionKind: ((Item) -> SessionListActiveSectionKind?)? = nil,
        yourTurnOrder: ((Item) -> SessionYourTurnOrder)? = nil
    ) -> SessionListSplit<Item> {
        var yourTurn: [Item] = []
        var working: [Item] = []
        var stopped: [Item] = []

        for item in items {
            // Threads classify by every member; plain rows by their own session.
            let kind = sectionKind.map { $0(item) }
                ?? SessionListPresentation.activeSectionKind(for: session(item), attention: attention(item))
            switch kind {
            case .yourTurn:
                yourTurn.append(item)
            case .working:
                working.append(item)
            case nil:
                stopped.append(item)
            }
        }

        // Your Turn holds its rows: a row that needs an answer first, then the most recent wait on the person,
        // then the id. A thread row's key walks its members, so each row's key is read once.
        func order(_ item: Item) -> SessionYourTurnOrder {
            if let yourTurnOrder { return yourTurnOrder(item) }
            return SessionListPresentation.yourTurnOrder(session(item), attention: attention(item))
        }
        yourTurn = yourTurn
            .map { (item: $0, order: order($0)) }
            .sorted { $0.order < $1.order }
            .map(\.item)
        working.sort { SessionListPresentation.compareWorking(session($0), session($1)) }
        stopped.sort {
            let lhs = session($0)
            let rhs = session($1)
            if lhs.lastActivity != rhs.lastActivity {
                return lhs.lastActivity > rhs.lastActivity
            }
            return lhs.id < rhs.id
        }

        return SessionListSplit(yourTurn: yourTurn, working: working, stopped: stopped)
    }
}
