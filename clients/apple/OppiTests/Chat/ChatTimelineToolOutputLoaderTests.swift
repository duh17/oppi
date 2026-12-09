import Foundation
import Testing
@testable import Oppi

@Suite("ExpandedToolOutputLoader")
@MainActor
struct ExpandedToolOutputLoaderTests {

    @Test func completionDispositionMapping() {
        #expect(
            ExpandedToolOutputLoader.completionDisposition(
                output: "ok",
                isTaskCancelled: false,
                activeSessionID: "session-a",
                currentSessionID: "session-a",
                itemExists: true
            ) == .apply
        )

        #expect(
            ExpandedToolOutputLoader.completionDisposition(
                output: "ok",
                isTaskCancelled: true,
                activeSessionID: "session-a",
                currentSessionID: "session-a",
                itemExists: true
            ) == .canceled
        )

        #expect(
            ExpandedToolOutputLoader.completionDisposition(
                output: "ok",
                isTaskCancelled: false,
                activeSessionID: "session-a",
                currentSessionID: "session-b",
                itemExists: true
            ) == .staleSession
        )

        #expect(
            ExpandedToolOutputLoader.completionDisposition(
                output: "ok",
                isTaskCancelled: false,
                activeSessionID: "session-a",
                currentSessionID: "session-a",
                itemExists: false
            ) == .missingItem
        )

        #expect(
            ExpandedToolOutputLoader.completionDisposition(
                output: "",
                isTaskCancelled: false,
                activeSessionID: "session-a",
                currentSessionID: "session-a",
                itemExists: true
            ) == .emptyOutput
        )
    }

    @Test func loadAppliesOutputAndReconfigures() async {
        let loader = ExpandedToolOutputLoader()
        var appliedOutput: String?
        var reconfigureCount = 0

        let request = makeRequest(
            tool: "bash",
            fetchToolOutput: { _, _ in "full output" },
            applyOutput: { output in
                appliedOutput = output.text
            },
            reconfigureItem: {
                reconfigureCount += 1
            }
        )

        loader.loadIfNeeded(request)

        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run {
                appliedOutput == "full output"
                    && reconfigureCount == 1
                    && loader.taskCountForTesting == 0
            }
        })
        #expect(loader.appliedCountForTesting == 1)
        #expect(loader.staleDiscardCountForTesting == 0)
    }

    @Test func staleSessionDoesNotApplyOutput() async {
        let loader = ExpandedToolOutputLoader()
        var applied = false

        let request = makeRequest(
            activeSessionID: "session-a",
            currentSessionID: { "session-b" },
            fetchToolOutput: { _, _ in "should-not-apply" },
            applyOutput: { _ in
                applied = true
            }
        )

        loader.loadIfNeeded(request)

        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run { loader.taskCountForTesting == 0 }
        })

        #expect(!applied)
        #expect(loader.appliedCountForTesting == 0)
        #expect(loader.staleDiscardCountForTesting == 1)
    }

    @Test func readToolEmptyOutputRetriesAndAppliesSecondAttempt() async {
        actor Attempts {
            var value = 0

            func next() -> Int {
                value += 1
                return value
            }

            func current() -> Int {
                value
            }
        }

        let loader = ExpandedToolOutputLoader()
        loader.retryDelayForTesting = 0.001
        let attempts = Attempts()
        var appliedOutput: String?

        let request = makeRequest(
            tool: "read",
            fetchToolOutput: { _, _ in
                let attempt = await attempts.next()
                if attempt == 1 {
                    return ""
                }
                return "retry output"
            },
            applyOutput: { output in
                appliedOutput = output.text
            }
        )

        loader.loadIfNeeded(request)

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { appliedOutput == "retry output" }
        })

        #expect(await attempts.current() >= 2)
        #expect(loader.appliedCountForTesting == 1)
        #expect(loader.staleDiscardCountForTesting >= 1)
    }

    @Test func nonReadEmptyOutputDoesNotRetry() async {
        actor Attempts {
            var value = 0
            func bump() {
                value += 1
            }

            func current() -> Int {
                value
            }
        }

        let loader = ExpandedToolOutputLoader()
        let attempts = Attempts()

        let request = makeRequest(
            tool: "bash",
            fetchToolOutput: { _, _ in
                await attempts.bump()
                return ""
            }
        )

        loader.loadIfNeeded(request)

        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run { loader.taskCountForTesting == 0 }
        })

        #expect(await attempts.current() == 1)
        #expect(loader.appliedCountForTesting == 0)
        #expect(loader.staleDiscardCountForTesting == 1)
    }

    @Test func readToolTerminalEmptyOutputReconfiguresToClearLoadingState() async {
        let loader = ExpandedToolOutputLoader()
        var reconfigureCount = 0
        var loadingDuringReconfigure: Bool?

        // attempt == 6 is terminal for current retry policy.
        let request = makeRequest(
            tool: "read",
            attempt: 6,
            fetchToolOutput: { _, _ in "" },
            reconfigureItem: {
                reconfigureCount += 1
                loadingDuringReconfigure = loader.isLoading("tool-1")
            }
        )

        loader.loadIfNeeded(request)

        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run {
                loader.taskCountForTesting == 0
                    && !loader.isLoading("tool-1")
            }
        })

        #expect(reconfigureCount == 1)
        #expect(loadingDuringReconfigure == false)
        #expect(loader.appliedCountForTesting == 0)
        #expect(loader.staleDiscardCountForTesting == 1)
    }

    @Test func fetchFailureReconfiguresToClearLoadingState() async {
        let loader = ExpandedToolOutputLoader()
        var reconfigureCount = 0
        var loadingDuringReconfigure: Bool?

        let request = makeRequest(
            tool: "read",
            fetchToolOutput: { _, _ in
                throw NSError(domain: "ExpandedToolOutputLoaderTests", code: -1)
            },
            reconfigureItem: {
                reconfigureCount += 1
                loadingDuringReconfigure = loader.isLoading("tool-1")
            }
        )

        loader.loadIfNeeded(request)

        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run {
                loader.taskCountForTesting == 0
                    && !loader.isLoading("tool-1")
                    && reconfigureCount == 1
            }
        })
        #expect(loadingDuringReconfigure == false)
        #expect(loader.appliedCountForTesting == 0)
    }

    @Test func cancelLoadTasksCancelsInFlightRequest() async {
        actor Probe {
            var started = 0
            var canceled = 0

            func markStarted() {
                started += 1
            }

            func markCanceled() {
                canceled += 1
            }

            func snapshot() -> (started: Int, canceled: Int) {
                (started, canceled)
            }
        }

        let loader = ExpandedToolOutputLoader()
        let probe = Probe()

        let request = makeRequest(
            itemID: "tool-cancel",
            tool: "bash",
            fetchToolOutput: { _, _ in
                await probe.markStarted()
                do {
                    try await suspendUntilCancelledForTesting()
                    return "late"
                } catch is CancellationError {
                    await probe.markCanceled()
                    throw CancellationError()
                }
            }
        )

        loader.loadIfNeeded(request)

        #expect(await waitForTestCondition(timeoutMs: 600) {
            await MainActor.run {
                loader.isLoading("tool-cancel")
                    && loader.taskCountForTesting == 1
            }
        })

        loader.cancelLoadTasks(for: ["tool-cancel"])

        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            let counts = await probe.snapshot()
            let done = await MainActor.run {
                loader.taskCountForTesting == 0
                    && !loader.isLoading("tool-cancel")
            }
            return counts.canceled == 1 && done
        })

        #expect(loader.canceledCountForTesting >= 1)
    }

    @Test func isLoadingStaysTrueDuringRetryBackoffUntilCompletionOrCancel() async {
        actor Gate {
            var attempts = 0
            func nextAttempt() -> Int {
                attempts += 1
                return attempts
            }
            func current() -> Int { attempts }
        }

        let loader = ExpandedToolOutputLoader()
        loader.retryDelayForTesting = 0.08
        let gate = Gate()
        var appliedOutput: String?

        let request = makeRequest(
            tool: "read",
            fetchToolOutput: { _, _ in
                let attempt = await gate.nextAttempt()
                return attempt == 1 ? "" : "full retry output"
            },
            applyOutput: { output in
                appliedOutput = output.text
            }
        )

        loader.loadIfNeeded(request)

        // Wait until attempt 1 has finished (empty output) and retry timer is scheduled.
        #expect(await waitForTestCondition(timeoutMs: 500) {
            let count = await gate.current()
            let awaitingRetry = await MainActor.run {
                loader.taskCountForTesting == 0 && loader.isLoading("tool-1")
            }
            return count == 1 && awaitingRetry
        })

        // A redundant attempt-0 trigger during retry backoff does not bypass the delay.
        loader.loadIfNeeded(request)
        #expect(await gate.current() == 1)
        #expect(loader.isLoading("tool-1"))

        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run {
                appliedOutput == "full retry output" && !loader.isLoading("tool-1")
            }
        })
        #expect(await gate.current() == 2)
    }
}

private func makeRequest(
    itemID: String = "tool-1",
    tool: String = "read",
    attempt: Int = 0,
    hasExistingOutput: @escaping () -> Bool = { false },
    activeSessionID: String = "session-a",
    currentSessionID: @escaping () -> String = { "session-a" },
    itemExists: @escaping () -> Bool = { true },
    isItemExpanded: @escaping () -> Bool = { true },
    fetchToolOutput: @escaping ExpandedToolOutputLoader.FetchToolOutput = { _, _ in "output" },
    applyOutput: @escaping (_ output: ExpandedToolOutputFetch.Result) -> Void = { _ in },
    reconfigureItem: @escaping () -> Void = {}
) -> ExpandedToolOutputLoader.LoadRequest {
    ExpandedToolOutputLoader.LoadRequest(
        itemID: itemID,
        tool: tool,
        outputPresentation: tool == "read" ? .init(kind: "fileContent", provenance: "result") : nil,
        outputByteCount: 0,
        attempt: attempt,
        hasExistingOutput: hasExistingOutput,
        activeSessionID: activeSessionID,
        currentSessionID: currentSessionID,
        itemExists: itemExists,
        isItemExpanded: isItemExpanded,
        fetchToolOutput: fetchToolOutput,
        applyOutput: applyOutput,
        reconfigureItem: reconfigureItem
    )
}
