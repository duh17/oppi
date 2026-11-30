import Foundation

/// The Live Activity card's model, folded from one server's sessions. It is the server's
/// `LiveActivityBoard` (server/src/live-activity-notifier.ts) rule for rule, so the card says the
/// same whichever side drives it (protocol/push/spec.md "Live Activity").
///
/// Counts are threads: a top-level session with its subagents. A thread shows once it has worked
/// a minute, or as soon as it waits on the person, so a run under a minute never shows. It stays
/// until nothing in it has worked or waited for two minutes, then counts as finished; work that
/// resumes before then keeps it on the card as if it never stopped. The card lasts from the
/// first thread that shows until ten minutes after the last one finished with none shown since.
struct LiveActivityBoard {
    static let showAfter: TimeInterval = 60
    static let finishGrace: TimeInterval = 2 * 60
    static let linger: TimeInterval = 10 * 60
    /// The relay's bound on each count; more shows as this.
    static let maxCount = 99

    private struct TrackedThread {
        /// When the thread last became active (a session in it working or blocked).
        var activeSince: Date
        /// On the card: active a minute, or it waited on the person. Stays until it finishes.
        var shown = false
        /// A shown thread with nothing working or waiting since then, not yet finished.
        var stoppedAt: Date?
    }

    private var threads: [String: TrackedThread] = [:]
    private var finished = 0
    /// When the last thread on the card finished, while none is on it.
    private var doneAt: Date?

    /// The card for `sessions` of `serverId` at `now`; nil when there is none.
    mutating func observe(
        _ sessions: [Session],
        serverId: String,
        now: Date
    ) -> OppiActivityAttributes.ContentState? {
        let byId = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var active: [String: (blocked: Bool, since: Date)] = [:]
        var top: (session: Session, since: Date)?
        for session in byId.values {
            let kind = SessionStatusKind.resolve(session: session, seenAt: nil)
            guard kind == .working || kind.isBlocked else { continue }
            let since = min(session.programStatus?.since ?? now, now)
            let root = Self.threadRoot(session, byId: byId)
            let entry = active[root]
            active[root] = (
                (entry?.blocked ?? false) || kind.isBlocked,
                min(entry?.since ?? since, since)
            )
            if kind.isBlocked, since < (top?.since ?? .distantFuture) { top = (session, since) }
        }

        var running = 0
        var needsYou = 0
        var runningSince = Date.distantFuture
        for (root, thread) in threads where active[root] == nil {
            guard thread.shown else {
                threads.removeValue(forKey: root)
                continue
            }
            let stoppedAt = thread.stoppedAt ?? now
            threads[root]?.stoppedAt = stoppedAt
            if now.timeIntervalSince(stoppedAt) >= Self.finishGrace {
                threads.removeValue(forKey: root)
                finished += 1
            } else {
                running += 1
                runningSince = min(runningSince, thread.activeSince)
            }
        }
        for (root, entry) in active {
            var thread = threads[root] ?? TrackedThread(activeSince: entry.since)
            thread.stoppedAt = nil
            if entry.blocked || now.timeIntervalSince(thread.activeSince) >= Self.showAfter {
                thread.shown = true
            }
            threads[root] = thread
            guard thread.shown else { continue }
            if entry.blocked {
                needsYou += 1
            } else {
                running += 1
                runningSince = min(runningSince, thread.activeSince)
            }
        }

        if running + needsYou > 0 {
            doneAt = nil
        } else if finished > 0 {
            let done = doneAt ?? now
            doneAt = done
            if now.timeIntervalSince(done) >= Self.linger {
                finished = 0
                doneAt = nil
            }
        }
        guard running + needsYou + finished > 0 else { return nil }

        var state = OppiActivityAttributes.ContentState(
            running: min(running, Self.maxCount),
            needsYou: min(needsYou, Self.maxCount)
        )
        if finished > 0 { state.finished = min(finished, Self.maxCount) }
        if needsYou > 0, let top {
            state.since = Int(top.since.timeIntervalSince1970)
            state.waiting = OppiActivityAttributes.Waiting(
                serverId: serverId,
                workspaceId: top.session.workspaceId,
                sessionId: top.session.id,
                name: top.session.name,
                message: top.session.programStatus?.message,
                kind: top.session.programStatus?.kind?.rawValue
            )
        } else if running > 0 {
            state.since = Int(runningSince.timeIntervalSince1970)
        }
        return state
    }

    /// When the card would change with no session change: the next thread to reach its minute
    /// or to finish, or the end of the "All done" linger.
    var nextChangeAt: Date? {
        var at = doneAt.map { $0.addingTimeInterval(Self.linger) }
        for thread in threads.values {
            let next = thread.shown
                ? thread.stoppedAt?.addingTimeInterval(Self.finishGrace)
                : thread.activeSince.addingTimeInterval(Self.showAfter)
            if let next { at = min(at ?? next, next) }
        }
        return at
    }

    /// The thread's top-level session id, or the topmost ancestor id when that session is gone.
    private static func threadRoot(_ session: Session, byId: [String: Session]) -> String {
        var current = session
        var seen: Set<String> = [session.id]
        while let parentId = current.parentSessionId {
            guard let parent = byId[parentId], seen.insert(parentId).inserted else { return parentId }
            current = parent
        }
        return current.id
    }
}
