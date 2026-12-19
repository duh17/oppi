import Foundation
import Observation

/// Who asks for a phone tool call, as the approval sheet names them. `machine` is this device's own name or the
/// paired server's name from the app's own server record, never a name the server sent.
struct PhoneToolCaller: Equatable, Sendable {
    struct Model: Equatable, Sendable {
        let provider: String
        let id: String
    }

    let kind: PhoneToolCallerKind
    let machine: String
    var sessionId: String?
    var sessionName: String?
    var workspaceName: String?
    /// The saved Agent the session runs, if any.
    var agent: String?
    var model: Model?
    /// The paired server's id in this app, for a server's call.
    var serverId: String?

    /// Whose idempotency keys a create's key is among: This iPhone's, or one paired server's.
    var idempotencyScope: String {
        switch kind {
        case .thisIPhone: kind.rawValue
        case .server: "\(kind.rawValue):\(serverId ?? "")"
        }
    }
}

/// One row of what the sheet shows: a label, its value, and the key of its accessibility id.
struct PhoneToolsApprovalDetail: Equatable, Sendable {
    let key: String
    let label: String
    let value: String
}

/// What the owner is asked: one call of one tool, by one caller.
struct PhoneToolsApprovalRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let tool: PhoneTool
    let caller: PhoneToolCaller
    /// What will be read or created, row by row.
    let details: [PhoneToolsApprovalDetail]
    let expiresAt: Date

    /// "Add an event to your calendar?", "Read your calendar events?", "List your calendars?"
    var title: String {
        switch tool {
        case .calendarList: String(localized: "List your calendars?")
        case .calendarEvents: String(localized: "Read your calendar events?")
        case .calendarCreateEvent: String(localized: "Add an event to your calendar?")
        }
    }
}

enum PhoneToolsApprovalAnswer: Equatable, Sendable {
    case allowOnce
    case alwaysAllow
    case deny
}

enum PhoneToolsApprovalOutcome: Equatable, Sendable {
    case allowed(always: Bool)
    case denied
    /// Not answered within the sheet's time.
    case expired
    /// Oppi left the screen while the sheet waited.
    case background
    /// The caller gave up (the turn stopped, the server cancelled the call).
    case cancelled
}

/// The one approval surface for phone tools, whoever calls: callers wait in `ask`, the sheet shows `presented`
/// (one at a time, oldest first) and answers it with `answer`. Only Swift code in this app reaches either; a
/// session's tools and scripts get the outcome, never the sheet.
///
/// Each request expires `timeout` after it was asked (`expired`), the app going to the background denies every
/// waiting request (`background`), and a caller that gives up removes its request (`cancelled`).
@MainActor @Observable
final class PhoneToolsApprovals {
    static let shared = PhoneToolsApprovals()
    nonisolated static let defaultTimeout: Duration = .seconds(120)

    /// Waiting requests, oldest first; the first is on screen.
    private(set) var queue: [PhoneToolsApprovalRequest] = []
    var presented: PhoneToolsApprovalRequest? { queue.first }

    @ObservationIgnored let timeout: Duration
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<PhoneToolsApprovalOutcome, Never>] = [:]
    @ObservationIgnored private var expiries: [UUID: Task<Void, Never>] = [:]

    init(timeout: Duration = PhoneToolsApprovals.defaultTimeout) {
        self.timeout = timeout
    }

    /// The deadline a request asked now gets.
    func deadline(from now: Date = Date()) -> Date {
        now.addingTimeInterval(Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
    }

    /// Queues `request` and waits for its outcome.
    func ask(_ request: PhoneToolsApprovalRequest) async -> PhoneToolsApprovalOutcome {
        let id = request.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: .cancelled) }
                waiters[id] = continuation
                queue.append(request)
                let timeout = timeout
                expiries[id] = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    self?.finish(id, .expired)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id, .cancelled) }
        }
    }

    /// The owner's answer to the request on screen.
    func answer(_ id: UUID, _ answer: PhoneToolsApprovalAnswer) {
        switch answer {
        case .allowOnce: finish(id, .allowed(always: false))
        case .alwaysAllow: finish(id, .allowed(always: true))
        case .deny: finish(id, .denied)
        }
    }

    /// Oppi left the screen: nobody can answer, so every waiting request is denied.
    func appEnteredBackground() {
        for request in queue { finish(request.id, .background) }
    }

    private func finish(_ id: UUID, _ outcome: PhoneToolsApprovalOutcome) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        expiries.removeValue(forKey: id)?.cancel()
        queue.removeAll { $0.id == id }
        waiter.resume(returning: outcome)
    }
}
