import Foundation

/// Shared active-session sectioning used by iOS and Mac session lists.
enum SessionListActiveSectionKind: Equatable {
    case yourTurn
    case working
}

/// What the list says about one row, resolved without this device's seen state: the section it lists in
/// and the status it reads.
struct SessionListClassification: Equatable, Sendable {
    /// The section the row lists in. Nil exactly when the row is stopped, unless it is a top-level session that
    /// stopped on an error, so it sits behind a thread's stopped fold whatever its settled outcome reads.
    let section: SessionListActiveSectionKind?
    let status: SessionStatusKind
    /// Whether the row stopped on an error it still holds (`Session.stoppedErrorReason`). A stopped error with
    /// no reason, which servers before Dismiss sent for every old error, is not one: nothing could clear it.
    let stoppedOnError: Bool

    /// Whether the row waits on the person: a blocked status on a row that lists live. A stopped row never
    /// does, however a lingering ask resolves it (`SessionStatusKind.resolve` leads with pending asks).
    var isBlocked: Bool { section != nil && status.isBlocked }

    /// What a thread strip calls the row: a row with no section reads stopped, unless it is a subagent that
    /// stopped on an error, which reads error until it is dismissed (the strip
    /// itself ends it sooner, `SessionThreadRollup.expiredFailures`); a settled outcome reads idle, since the
    /// strip has no Done. The strip's counts (`SessionThreadStripSummary.Bucket`) and its headline both read
    /// this, so they agree on what a member is.
    var settledKind: SessionStatusKind {
        guard section != nil || stoppedOnError else { return .stopped }
        return status == .done ? .idle : status
    }
}

struct SessionListAttentionCounts: Equatable, Sendable {
    var askCount: Int

    static let none = SessionListAttentionCounts(askCount: 0)

    var hasAttention: Bool {
        askCount > 0
    }
}

enum SessionListAttentionMerger {
    static func askCount(
        listCount: Int,
        hasPendingAsk: Bool,
        hasPendingExtensionDialog: Bool
    ) -> Int {
        // `pendingAskCount` drives the “Question” badge. Sheet-backed
        // extension dialogs are not necessarily questions; widget/status
        // surfaces and background agent UI must not make a row look like it is
        // waiting for a user answer.
        _ = hasPendingExtensionDialog
        return max(listCount, hasPendingAsk ? 1 : 0)
    }
}

struct SessionListRefreshPollingPolicy: Equatable {
    private(set) var gracePollsRemaining: Int = 0
    private var hadActiveWork = false
    let postTransitionGracePolls: Int

    init(postTransitionGracePolls: Int = 2) {
        self.postTransitionGracePolls = postTransitionGracePolls
    }

    mutating func shouldRefresh(hasActiveWork: Bool, hasAttention: Bool) -> Bool {
        if hasActiveWork {
            hadActiveWork = true
            gracePollsRemaining = postTransitionGracePolls
            return true
        }

        if hadActiveWork {
            hadActiveWork = false
            gracePollsRemaining = max(gracePollsRemaining, postTransitionGracePolls)
        }

        if hasAttention {
            return true
        }

        if gracePollsRemaining > 0 {
            gracePollsRemaining -= 1
            return true
        }

        return false
    }
}

/// Where a Your Turn row lists: whether it needs an answer, when it started waiting on the person, then its
/// id.
///
/// A row that needs an answer stays above the rows that only report a result, and that tier moves only when a
/// row's state changes, never as activity streams. Below it rows hold their places while their sessions
/// stream: a waiting member of a crew does not shift because a worker beside it is busy, and a row's own
/// activity never reorders it.
struct SessionYourTurnOrder: Comparable, Sendable {
    let isBlocked: Bool
    let waitingSince: Date
    let id: String

    /// A row that needs an answer first, then the row that started waiting most recently, then the id.
    static func < (lhs: SessionYourTurnOrder, rhs: SessionYourTurnOrder) -> Bool {
        if lhs.isBlocked != rhs.isBlocked { return lhs.isBlocked }
        if lhs.waitingSince != rhs.waitingSince { return lhs.waitingSince > rhs.waitingSince }
        return lhs.id < rhs.id
    }
}

enum SessionListPresentation {
    /// The list's classification of a row: Working = working. Your Turn = blocked, done, error, and idle,
    /// and a top-level session that stopped on an error (`Session.stoppedErrorReason`) until it is dismissed.
    /// Any other stopped session is in neither, whatever its settled outcome was: a subagent's stopped error
    /// counts as an error on its thread's strip, and does not lift its stopped thread into Your Turn. Whether a done or error outcome
    /// is seen does not move a row, so no seen state is needed; every summary that says what a set of rows
    /// holds reads this, so they all answer the same question.
    static func classify(
        _ session: Session,
        attention: SessionListAttentionCounts = .none
    ) -> SessionListClassification {
        let status = SessionStatusKind.resolve(session: session, pendingAskCount: attention.askCount, seenAt: nil)
        return SessionListClassification(
            section: section(for: session, status: status),
            status: status,
            stoppedOnError: session.stoppedErrorReason != nil
        )
    }

    /// A stopped session is stopped however its program status reads, unless it is a top-level session that
    /// stopped on an error: that is the fold's own test.
    private static func section(for session: Session, status: SessionStatusKind) -> SessionListActiveSectionKind? {
        if session.status == .stopped {
            return session.stoppedErrorReason != nil && session.parentSessionId == nil ? .yourTurn : nil
        }
        switch status {
        case .working: return .working
        case .stopped: return nil
        case .needsApproval, .question, .signIn, .error, .done, .idle: return .yourTurn
        }
    }

    static func activeSectionKind(
        for session: Session,
        attention: SessionListAttentionCounts = .none
    ) -> SessionListActiveSectionKind? {
        classify(session, attention: attention).section
    }

    /// Your Turn order for a row that is its own session: a row that needs an answer first, then when it
    /// started waiting on the person, then its id. Blocking restarts the wait (`waitingSince`), so a question
    /// that just arrived also lists above the other rows that need an answer.
    static func yourTurnOrder(
        _ session: Session,
        attention: SessionListAttentionCounts = .none
    ) -> SessionYourTurnOrder {
        let classification = classify(session, attention: attention)
        return SessionYourTurnOrder(
            isBlocked: classification.isBlocked,
            waitingSince: waitingSince(session),
            id: session.id
        )
    }

    /// When a row started waiting on the person.
    ///
    /// `ProgramStatus.since` is the server's own change time for the state it derives, and the derivation
    /// keeps it while `state` and `kind` stay put. So a pending question, a sign-in, an unseen Done or Error,
    /// and an Idle each date the moment the row entered Your Turn, and streaming activity never touches it: it
    /// is the one stable key the client already holds.
    ///
    /// A session whose server sends no program status (`programStatus` is absent on servers that predate it)
    /// has no such record, so its own latest activity stands in. That is the closest thing this client knows
    /// to the moment it started waiting, but it can still move, which is the one case where a Your Turn row
    /// may reorder without entering or leaving the section.
    static func waitingSince(_ session: Session) -> Date {
        session.programStatus?.since ?? session.lastActivity
    }

    /// Working order: the newest launch first, then the id. Neither changes while a session works, so a
    /// working row never moves as its own activity streams. `lastActivity` must not order these rows: a
    /// fan-out launch creates its children in the same millisecond (three workers of one crew shared a
    /// `createdAt`), so ordering them by activity swapped two rows on every streaming event.
    static func compareWorking(_ lhs: Session, _ rhs: Session) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return lhs.id < rhs.id
    }
}
