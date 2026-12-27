import Foundation

func waitForTestCondition(
    timeout: Duration = .seconds(1),
    poll: Duration = .milliseconds(20),
    _ predicate: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)

    while ContinuousClock.now < deadline {
        if await predicate() {
            return true
        }
        await Task.yield()
        try? await Task.sleep(for: poll)
    }

    return await predicate()
}

func waitForTestCondition(
    timeoutMs: Int,
    pollMs: Int = 20,
    _ predicate: @escaping @Sendable () async -> Bool
) async -> Bool {
    await waitForTestCondition(
        timeout: .milliseconds(timeoutMs),
        poll: .milliseconds(max(1, pollMs)),
        predicate
    )
}

/// How many turns of the wait below `timeout` buys on an idle machine, where one turn
/// costs one `poll`. Microseconds, because a `Duration` in attoseconds overflows.
private func mainActorTurns(in timeout: Duration, per poll: Duration) -> Int {
    func microseconds(_ duration: Duration) -> Int64 {
        duration.components.seconds * 1_000_000 + duration.components.attoseconds / 1_000_000_000_000
    }
    return max(1, Int(microseconds(timeout) / max(1, microseconds(poll))))
}

/// No wait for the main actor outlives this, so a condition that never holds still fails
/// the test, well inside Swift Testing's ten-minute limit.
private let noProgressCeiling: Duration = .seconds(60)

/// Waits for a condition on the main actor. The budget is progress, not seconds: the loop
/// counts the main-actor turns it takes, the unit the run loop delivers the app's work in.
/// A gate machine running four shards starves this process for seconds at a time, and a
/// wall-clock deadline expired in those seconds before the app's next turn — then the state
/// the test waited for arrived, and the test had already failed. Turns cannot pass while
/// the process is not running, so the same starvation only makes the wait take longer.
/// `timeout` still sizes what the caller asked for: that many turns is about `timeout` on
/// an idle machine, and a regression fails there, never later than `noProgressCeiling`.
@MainActor
func waitForMainActorCondition(
    timeout: Duration = .seconds(1),
    poll: Duration = .milliseconds(20),
    _ predicate: () -> Bool
) async -> Bool {
    let started = ContinuousClock.now

    for _ in 0..<mainActorTurns(in: timeout, per: poll) {
        if predicate() {
            return true
        }
        await Task.yield()
        try? await Task.sleep(for: poll)
        if ContinuousClock.now - started >= noProgressCeiling {
            break
        }
    }

    return predicate()
}

@MainActor
func waitForMainActorConditionToStayTrue(
    for duration: Duration,
    poll: Duration = .milliseconds(20),
    _ predicate: () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: duration)

    while ContinuousClock.now < deadline {
        if !predicate() {
            return false
        }
        await Task.yield()
        try? await Task.sleep(for: poll)
    }

    return predicate()
}

/// The wait above at five seconds, asked often: for what another task does at once.
@MainActor
func waitUntilOnMain(_ predicate: () -> Bool) async -> Bool {
    await waitForMainActorCondition(timeout: .seconds(5), poll: .milliseconds(2), predicate)
}

/// Waits until the handler answered `path`, in main-actor turns and with no turn
/// budget: the test's `.timeLimit` bounds an answer that never comes, and its
/// cancellation ends the wait with an error rather than leaving it spinning. `layout`
/// runs each turn, as `waitForMainActorCondition` does, so a screen mounted
/// while the test waits gets the layout pass that makes it appear and ask.
@MainActor
func waitForAnswer(
    _ answer: RouteAnswer,
    toPathEndingIn path: String,
    layout: () -> Void = {}
) async throws {
    while !answer.hasAnswered(pathEndingIn: path) {
        layout()
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))
    }
}
