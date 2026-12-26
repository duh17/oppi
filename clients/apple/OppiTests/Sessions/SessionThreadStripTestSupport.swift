import Foundation
@testable import Oppi

/// A session whose own status, resolved without this device's seen state, is `kind`. The strip reads
/// the record, so every fixture has to carry the record that resolves to the state it stands for.
func threadStripSession(_ id: String, parent: String? = "root", _ kind: SessionStatusKind) -> Session {
    var session = Session(
        id: id,
        workspaceId: "ws",
        name: id,
        status: .ready,
        createdAt: Date(timeIntervalSince1970: 1_000),
        lastActivity: Date(timeIntervalSince1970: 1_000),
        messageCount: 3,
        tokens: TokenUsage(input: 0, output: 0),
        cost: 0,
        parentSessionId: parent
    )
    let since = Date(timeIntervalSince1970: 2_000)
    switch kind {
    case .working:
        session.status = .busy
        session.currentTurnStartedAt = since
        session.programStatus = ProgramStatus(state: .working, since: since)
    case .needsApproval: session.programStatus = ProgramStatus(state: .blocked, kind: .permission, since: since)
    case .question: session.programStatus = ProgramStatus(state: .blocked, kind: .question, since: since)
    case .signIn: session.programStatus = ProgramStatus(state: .blocked, kind: .auth, since: since)
    case .error: session.programStatus = ProgramStatus(state: .error, since: since)
    case .done: session.programStatus = ProgramStatus(state: .done, since: since)
    case .idle: session.programStatus = ProgramStatus(state: .idle, since: since)
    case .stopped: session.status = .stopped
    }
    return session
}
