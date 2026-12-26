import os

/// What was worked out for a key, for work a streamed message would repeat at
/// each tick: text builds off the main actor too, so a lock guards it. It
/// starts empty again once it holds `limit`.
final class LockedMemo<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private let limit: Int
    private let kept = OSAllocatedUnfairLock(initialState: [Key: Value]())

    init(limit: Int) {
        self.limit = limit
    }

    func value(for key: Key, make: () -> Value) -> Value {
        if let known = kept.withLock({ $0[key] }) { return known }
        let made = make()
        kept.withLock {
            if $0.count >= limit { $0.removeAll() }
            $0[key] = made
        }
        return made
    }
}
