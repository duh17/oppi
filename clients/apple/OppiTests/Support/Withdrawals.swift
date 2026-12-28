import Foundation

/// The pairing requests a wait took back, as `<approval id> <pending token>`.
final class Withdrawals: @unchecked Sendable {
    private let lock = NSLock()
    private var taken: [String] = []

    var all: [String] { lock.withLock { taken } }

    @Sendable func record(approvalId: String, pendingToken: String) async throws {
        lock.withLock { taken.append("\(approvalId) \(pendingToken)") }
    }
}
