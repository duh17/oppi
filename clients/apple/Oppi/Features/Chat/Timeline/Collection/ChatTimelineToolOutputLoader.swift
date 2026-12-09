import Foundation

/// Isolated collaborator for loading expanded tool output + retry scheduling.
///
/// Keeps task/retry bookkeeping out of `ChatTimelineController`
/// while preserving the same externally observed behavior.
@MainActor
final class ExpandedToolOutputLoader {
    typealias FetchToolOutput = (_ sessionId: String, _ toolCallId: String) async throws -> ExpandedToolOutputFetch.Result

    struct LoadRequest {
        let itemID: String
        let tool: String
        var outputPresentation: ToolOutputPresentation? = nil
        let outputByteCount: Int
        let attempt: Int
        let hasExistingOutput: () -> Bool
        let activeSessionID: String
        let currentSessionID: () -> String
        let itemExists: () -> Bool
        let isItemExpanded: () -> Bool
        var isItemDone: () -> Bool = { true }
        let fetchToolOutput: FetchToolOutput
        let applyOutput: (_ output: ExpandedToolOutputFetch.Result) -> Void
        let reconfigureItem: () -> Void

        func retrying(attempt nextAttempt: Int) -> Self {
            Self(
                itemID: itemID,
                tool: tool,
                outputPresentation: outputPresentation,
                outputByteCount: outputByteCount,
                attempt: nextAttempt,
                hasExistingOutput: hasExistingOutput,
                activeSessionID: activeSessionID,
                currentSessionID: currentSessionID,
                itemExists: itemExists,
                isItemExpanded: isItemExpanded,
                isItemDone: isItemDone,
                fetchToolOutput: fetchToolOutput,
                applyOutput: applyOutput,
                reconfigureItem: reconfigureItem
            )
        }
    }

    enum CompletionDisposition: Equatable {
        case apply
        case canceled
        case staleSession
        case missingItem
        case emptyOutput
    }

    #if DEBUG
        var fetchOverrideForTesting: FetchToolOutput?
        var retryDelayForTesting: TimeInterval?

        private(set) var canceledCountForTesting = 0
        private(set) var staleDiscardCountForTesting = 0
        private(set) var appliedCountForTesting = 0

        // periphery:ignore - accessed via ChatTimelineCollectionView wrapper
        var taskCountForTesting: Int {
            loadState.taskCount
        }

        // periphery:ignore - accessed via ChatTimelineCollectionView wrapper
        var loadingIDsForTesting: Set<String> {
            loadState.loadingIDs
        }
    #endif

    private struct PendingRetry {
        let token: UInt64
        let work: DispatchWorkItem
    }

    private var loadState = ToolOutputLoadState()
    private var pendingRetryByID: [String: PendingRetry] = [:]
    private var nextRetryToken: UInt64 = 0
    /// Done items whose fetch settled without producing complete output (terminal error,
    /// exhausted empty retries, or a preview-only result). Prevents automatic configure/display
    /// fetches from looping on `reconfigureItem()`, and stops blocking full-screen readers.
    private var settledWithoutCompleteOutputIDs: Set<String> = []

    private static let retryMaxAttempts = 6
    private static let retryBaseDelay: TimeInterval = 0.45
    private static let retryMaxDelay: TimeInterval = 2.0

    func isLoading(_ itemID: String) -> Bool {
        loadState.isLoading(itemID) || pendingRetryByID[itemID] != nil
    }

    func hasSettledWithoutCompleteOutput(_ itemID: String) -> Bool {
        settledWithoutCompleteOutputIDs.contains(itemID)
    }

    func clearSettledWithoutCompleteOutput(for itemIDs: Set<String>) {
        settledWithoutCompleteOutputIDs.subtract(itemIDs)
    }

    func loadIfNeeded(_ request: LoadRequest) {
        guard !request.hasExistingOutput(),
              !loadState.isLoading(request.itemID) else {
            return
        }
        if request.attempt == 0, pendingRetryByID[request.itemID] != nil {
            return
        }

        settledWithoutCompleteOutputIDs.remove(request.itemID)

        let task = Task { [weak self, request] in
            let output: ExpandedToolOutputFetch.Result
            do {
                output = try await request.fetchToolOutput(request.activeSessionID, request.itemID)
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.cancelRetryWork(for: request.itemID)
                    self.loadState.finish(itemID: request.itemID)

                    // Clear stale "Loading …" UI for terminal fetch failures.
                    // Finish first so the row paints without isLoadingOutput.
                    // Canceled tasks are handled by explicit cancel paths.
                    if !Task.isCancelled,
                       request.activeSessionID == request.currentSessionID(),
                       request.itemExists() {
                        if request.isItemDone() {
                            self.settledWithoutCompleteOutputIDs.insert(request.itemID)
                        }
                        request.reconfigureItem()
                    }
                }
                return
            }

            await MainActor.run {
                guard let self else { return }

                let disposition = Self.completionDisposition(
                    output: output.text,
                    isTaskCancelled: Task.isCancelled,
                    activeSessionID: request.activeSessionID,
                    currentSessionID: request.currentSessionID(),
                    itemExists: request.itemExists()
                )

                guard disposition == .apply else {
                    #if DEBUG
                        switch disposition {
                        case .staleSession, .missingItem, .emptyOutput:
                            self.staleDiscardCountForTesting += 1
                        case .canceled, .apply:
                            break
                        }
                    #endif

                    if disposition == .emptyOutput {
                        let didScheduleRetry = self.scheduleRetryIfNeeded(for: request)
                        self.loadState.finish(itemID: request.itemID)
                        if !didScheduleRetry {
                            self.cancelRetryWork(for: request.itemID)
                            if request.isItemDone() {
                                self.settledWithoutCompleteOutputIDs.insert(request.itemID)
                            }
                            request.reconfigureItem()
                        }
                    } else {
                        self.cancelRetryWork(for: request.itemID)
                        self.loadState.finish(itemID: request.itemID)
                    }

                    return
                }

                self.cancelRetryWork(for: request.itemID)
                request.applyOutput(output)
                if output.previewOnly {
                    if request.isItemDone() {
                        self.settledWithoutCompleteOutputIDs.insert(request.itemID)
                    }
                } else {
                    self.settledWithoutCompleteOutputIDs.remove(request.itemID)
                }
                #if DEBUG
                    self.appliedCountForTesting += 1
                #endif
                self.loadState.finish(itemID: request.itemID)
                request.reconfigureItem()
            }
        }

        loadState.start(itemID: request.itemID, task: task)
    }

    func cancelRetryWork(for itemID: String) {
        pendingRetryByID.removeValue(forKey: itemID)?.work.cancel()
    }

    func cancelAllRetryWork() {
        for retry in pendingRetryByID.values {
            retry.work.cancel()
        }
        pendingRetryByID.removeAll(keepingCapacity: false)
    }

    func cancelLoadTasks(for itemIDs: Set<String>) {
        let canceled = loadState.cancel(for: itemIDs)
        #if DEBUG
            canceledCountForTesting += canceled
        #endif

        settledWithoutCompleteOutputIDs.subtract(itemIDs)
        for itemID in itemIDs {
            cancelRetryWork(for: itemID)
        }
    }

    func cancelAllWork() {
        let canceled = loadState.cancelAll()
        #if DEBUG
            canceledCountForTesting += canceled
        #endif
        settledWithoutCompleteOutputIDs.removeAll()
        cancelAllRetryWork()
    }

    static func completionDisposition(
        output: String,
        isTaskCancelled: Bool,
        activeSessionID: String,
        currentSessionID: String,
        itemExists: Bool
    ) -> CompletionDisposition {
        if isTaskCancelled {
            return .canceled
        }
        if activeSessionID != currentSessionID {
            return .staleSession
        }
        if !itemExists {
            return .missingItem
        }
        if output.isEmpty {
            return .emptyOutput
        }
        return .apply
    }

    private func scheduleRetryIfNeeded(for request: LoadRequest) -> Bool {
        guard request.outputPresentation?.kind == "fileContent",
              request.outputPresentation?.provenance != "requested" else { return false }
        guard request.attempt < Self.retryMaxAttempts else { return false }
        guard request.isItemExpanded() else { return false }

        cancelRetryWork(for: request.itemID)

        let nextAttempt = request.attempt + 1
        let delay: TimeInterval
        #if DEBUG
            delay = retryDelayForTesting ?? min(
                Self.retryMaxDelay,
                Self.retryBaseDelay * pow(1.6, Double(request.attempt))
            )
        #else
            delay = min(
                Self.retryMaxDelay,
                Self.retryBaseDelay * pow(1.6, Double(request.attempt))
            )
        #endif

        nextRetryToken &+= 1
        let token = nextRetryToken
        let retryRequest = request.retrying(attempt: nextAttempt)
        let retryWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.pendingRetryByID[retryRequest.itemID]?.token == token else {
                return
            }
            self.pendingRetryByID.removeValue(forKey: retryRequest.itemID)
            guard retryRequest.isItemExpanded(),
                  retryRequest.itemExists() else {
                return
            }

            self.loadIfNeeded(retryRequest)
        }

        pendingRetryByID[request.itemID] = PendingRetry(token: token, work: retryWork)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retryWork)
        return true
    }
}

private struct ToolOutputLoadState {
    var loadingIDs: Set<String> = []
    var tasks: [String: Task<Void, Never>] = [:]

    // periphery:ignore - used by taskCountForTesting in DEBUG builds
    var taskCount: Int {
        tasks.count
    }

    func isLoading(_ itemID: String) -> Bool {
        loadingIDs.contains(itemID) || tasks[itemID] != nil
    }

    mutating func start(itemID: String, task: Task<Void, Never>) {
        loadingIDs.insert(itemID)
        tasks[itemID] = task
    }

    mutating func finish(itemID: String) {
        loadingIDs.remove(itemID)
        tasks.removeValue(forKey: itemID)
    }

    mutating func cancel(for itemIDs: Set<String>) -> Int {
        guard !itemIDs.isEmpty else { return 0 }

        var canceled = 0
        for itemID in itemIDs {
            if let task = tasks.removeValue(forKey: itemID) {
                task.cancel()
                canceled += 1
            }
            loadingIDs.remove(itemID)
        }

        return canceled
    }

    mutating func cancelAll() -> Int {
        let canceled = tasks.count
        for task in tasks.values {
            task.cancel()
        }
        tasks.removeAll()
        loadingIDs.removeAll()
        return canceled
    }
}
