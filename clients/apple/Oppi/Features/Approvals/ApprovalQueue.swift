import Foundation
import Observation
import UIKit

enum ApprovalAnswer: Equatable, Sendable {
    case allowOnce
    case alwaysAllow
    case deny
}

enum ApprovalOutcome: Equatable, Sendable {
    case allowed(always: Bool)
    case denied
    /// Not answered within the sheet's time.
    case expired
    /// Oppi left the screen while the sheet waited.
    case background
    /// The caller gave up (the turn stopped, the server cancelled the call).
    case cancelled
}

/// One approval surface, whoever calls: callers wait in `ask`, the sheet shows `presented` (one at a time, oldest
/// first) and answers it with `answer`. Only Swift code in this app reaches either; a session's tools and scripts get
/// the outcome, never the sheet. Phone tools and MCP servers on This iPhone each have one (`ApprovalQueues`).
///
/// Each request expires `timeout` after it was asked (`expired`), the app going to the background denies every
/// waiting request (`background`), and a caller that gives up removes its request (`cancelled`).
@MainActor @Observable
final class ApprovalQueue<Request: Identifiable & Sendable> where Request.ID == UUID {
    /// Waiting requests, oldest first; the first is on screen.
    private(set) var queue: [Request] = []
    var presented: Request? { queue.first }

    @ObservationIgnored let timeout: Duration
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<ApprovalOutcome, Never>] = [:]
    @ObservationIgnored private var expiries: [UUID: Task<Void, Never>] = [:]

    init(timeout: Duration = .seconds(120)) {
        self.timeout = timeout
    }

    /// The deadline a request asked now gets.
    func deadline(from now: Date = Date()) -> Date {
        now.addingTimeInterval(Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
    }

    /// Queues `request` and waits for its outcome.
    func ask(_ request: Request) async -> ApprovalOutcome {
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
    func answer(_ id: UUID, _ answer: ApprovalAnswer) {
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

    private func finish(_ id: UUID, _ outcome: ApprovalOutcome) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        expiries.removeValue(forKey: id)?.cancel()
        queue.removeAll { $0.id == id }
        waiter.resume(returning: outcome)
    }
}

/// The app's approval queues.
@MainActor
enum ApprovalQueues {
    static let phoneTools = ApprovalQueue<PhoneToolsApprovalRequest>()
    static let deviceMcp = ApprovalQueue<DeviceMcpApprovalRequest>()
}

/// Presents the sheet for a queue's `presented` request over whatever the window shows, in a router modal slot on the
/// app root, driven from the root's `updateProperties()`; one sheet at a time at full height, the next after an
/// answer. The sheet cannot be swiped away; a dismissal by anything else is a denial.
@MainActor
final class ApprovalPresentation<Request: Identifiable & Sendable> where Request.ID == UUID {
    private let slot = RouterModalPresenter()
    private let approvals: ApprovalQueue<Request>
    private let root: AppRootEnvironment
    private let sheet: @MainActor (Request, ApprovalQueue<Request>) -> UIViewController

    init(
        approvals: ApprovalQueue<Request>,
        root: AppRootEnvironment,
        anchor: UIViewController,
        sheet: @escaping @MainActor (Request, ApprovalQueue<Request>) -> UIViewController
    ) {
        self.approvals = approvals
        self.root = root
        self.sheet = sheet
        slot.anchor = anchor
    }

    /// Reads `approvals.presented`, so the anchor's `updateProperties()` runs again when it changes.
    func update() {
        let presented = approvals.presented
        let approvals = approvals
        let sheet = sheet
        slot.update(
            id: presented?.id,
            // Full height: who asks, what goes where, and the answers show without a scroll.
            presentation: .sheet.detents([.large()]).inNavigation(),
            root: root,
            clear: { if let id = presented?.id { approvals.answer(id, .deny) } },
            screen: {
                guard let presented else { return .controller({ UIViewController() }) }
                return .controller({ sheet(presented, approvals) })
            }
        )
    }

    func anchorDidAppear() {
        slot.sync()
    }
}
