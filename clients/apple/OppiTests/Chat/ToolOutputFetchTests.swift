import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("Tool output fetch")
@MainActor
struct ToolOutputFetchTests {
    @Test func expandFetchPolicySkipsNetworkForHeldShellPreviewOnly() {
        #expect(
            ExpandedToolOutputFetch.shouldSkipExpandFetch(
                availability: .init(complete: false, source: "sidecar"),
                hasCompleteOutput: false,
                storedPreview: "tail preview"
            )
        )
        #expect(
            ExpandedToolOutputFetch.shouldSkipExpandFetch(
                availability: .init(complete: false, source: "sidecar"),
                hasCompleteOutput: false,
                storedPreview: "hit"
            )
        )
        #expect(
            !ExpandedToolOutputFetch.shouldSkipExpandFetch(
                availability: nil,
                hasCompleteOutput: false,
                storedPreview: "file body"
            )
        )
        let skipsEmptyPreview = ExpandedToolOutputFetch.shouldSkipExpandFetch(
            availability: .init(complete: false, source: "sidecar"),
            hasCompleteOutput: false,
            storedPreview: ""
        )
        #expect(!skipsEmptyPreview)
        #expect(
            ExpandedToolOutputFetch.shouldSkipExpandFetch(
                availability: .init(complete: true),
                hasCompleteOutput: false,
                storedPreview: "",
                hasOnlyMedia: true
            )
        )
        #expect(
            ExpandedToolOutputFetch.shouldSkipExpandFetch(
                availability: nil,
                hasCompleteOutput: true,
                storedPreview: "file body"
            )
        )
    }

    @Test func sidecarWindowCompletenessDrivesPreviewOnlyStorage() {
        let text = String(repeating: "a", count: 4096)
        let incomplete = ToolOutputSidecarWindow(
            text: text,
            endByteOffset: text.utf8.count,
            totalBytes: text.utf8.count + 64 * 1024
        )
        #expect(!incomplete.isComplete)
        let preview = ExpandedToolOutputFetch.Result(incomplete)
        #expect(preview.text == text)
        #expect(preview.previewOnly)
        #expect(preview.totalBytes == incomplete.totalBytes)

        let complete = ToolOutputSidecarWindow(
            text: text,
            endByteOffset: text.utf8.count,
            totalBytes: text.utf8.count
        )
        #expect(complete.isComplete)
        let stored = ExpandedToolOutputFetch.Result(complete)
        #expect(!stored.previewOnly)
        #expect(stored.totalBytes == nil)
    }

    @Test func sessionSwitchCancelsInFlightToolOutputLoad() async {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let probe = TimelineFetchProbe()

        harness.coordinator._fetchToolOutputForTesting = { _, _ in
            await probe.markStarted()
            do {
                try await suspendUntilCancelledForTesting()
                return "late output"
            } catch is CancellationError {
                await probe.markCanceled()
                throw CancellationError()
            }
        }

        harness.coordinator._triggerLoadFullToolOutputForTesting(
            itemID: "tool-1",
            tool: "bash",
            outputByteCount: 128,
            in: harness.collectionView
        )

        #expect(await waitForTimelineCondition(timeoutMs: 600) {
            await MainActor.run {
                harness.coordinator._toolOutputLoadTaskCountForTesting == 1
            }
        })

        let sessionB = makeTimelineConfiguration(
            sessionId: "session-b",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: sessionB, to: harness.collectionView)

        #expect(await waitForTimelineCondition(timeoutMs: 800) {
            let counts = await probe.snapshot()
            let taskCount = await MainActor.run {
                harness.coordinator._toolOutputLoadTaskCountForTesting
            }
            return counts.canceled == 1 && taskCount == 0
        })

        #expect(harness.coordinator._loadingToolOutputIDsForTesting.isEmpty)
        #expect(harness.toolOutputStore.fullOutput(for: "tool-1").isEmpty)
        #expect(harness.coordinator._toolOutputCanceledCountForTesting >= 1)
    }

    @Test func removedItemCancelsInFlightToolOutputLoad() async {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let probe = TimelineFetchProbe()

        harness.coordinator._fetchToolOutputForTesting = { _, _ in
            await probe.markStarted()
            do {
                try await suspendUntilCancelledForTesting()
                return "late output"
            } catch is CancellationError {
                await probe.markCanceled()
                throw CancellationError()
            }
        }

        harness.coordinator._triggerLoadFullToolOutputForTesting(
            itemID: "tool-1",
            tool: "bash",
            outputByteCount: 128,
            in: harness.collectionView
        )

        #expect(await waitForTimelineCondition(timeoutMs: 600) {
            await MainActor.run {
                harness.coordinator._toolOutputLoadTaskCountForTesting == 1
            }
        })

        let removed = makeTimelineConfiguration(
            items: [],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: removed, to: harness.collectionView)

        #expect(await waitForTimelineCondition(timeoutMs: 800) {
            let counts = await probe.snapshot()
            let taskCount = await MainActor.run {
                harness.coordinator._toolOutputLoadTaskCountForTesting
            }
            return counts.canceled == 1 && taskCount == 0
        })

        #expect(harness.coordinator._loadingToolOutputIDsForTesting.isEmpty)
        #expect(harness.toolOutputStore.fullOutput(for: "tool-1").isEmpty)
        #expect(harness.coordinator._toolOutputCanceledCountForTesting >= 1)
    }

    @Test func successfulToolOutputFetchAppendsAndClearsTaskState() async {
        let harness = makeTimelineHarness(sessionId: "session-a")

        harness.coordinator._fetchToolOutputForTesting = { _, _ in
            try await Task.sleep(for: .milliseconds(20))
            return "full output body"
        }

        harness.coordinator._triggerLoadFullToolOutputForTesting(
            itemID: "tool-1",
            tool: "bash",
            outputByteCount: 128,
            in: harness.collectionView
        )

        #expect(await waitForTimelineCondition(timeoutMs: 800) {
            await MainActor.run {
                harness.toolOutputStore.fullOutput(for: "tool-1") == "full output body"
            }
        })

        #expect(harness.coordinator._toolOutputAppliedCountForTesting == 1)
        #expect(harness.coordinator._toolOutputStaleDiscardCountForTesting == 0)
        #expect(harness.coordinator._toolOutputLoadTaskCountForTesting == 0)
        #expect(harness.coordinator._loadingToolOutputIDsForTesting.isEmpty)
    }

    @Test func previewOnlyShellOutputSkipsNetworkOnExpand() async {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let toolID = "tool-shell-preview"
        let preview = "line79\nline80\n"
        harness.toolArgsStore.setOutputPresentation(.init(kind: "terminal"), for: toolID)
        harness.toolArgsStore.setOutputAvailability(.init(complete: false, totalBytes: 50_000, source: "sidecar"), for: toolID)

        harness.toolOutputStore.replace(preview, for: toolID, previewOnly: true, totalBytes: 50_000)

        let shellConfig = makeTimelineConfiguration(
            items: [
                .toolCall(
                    id: toolID,
                    tool: "bash",
                    argsSummary: "command: find /",
                    outputPreview: preview,
                    outputByteCount: 50_000,
                    isError: false,
                    isDone: true
                ),
            ],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: shellConfig, to: harness.collectionView)

        harness.coordinator._fetchToolOutputForTesting = { _, _ in
            "SHOULD-NOT-FETCH-FULL-SIDECAR"
        }

        harness.coordinator.collectionView(
            harness.collectionView,
            didSelectItemAt: IndexPath(item: 0, section: 0)
        )

        #expect(harness.reducer.expandedItemIDs.contains(toolID))
        #expect(harness.coordinator._toolOutputLoadTaskCountForTesting == 0)
        #expect(harness.coordinator._toolOutputAppliedCountForTesting == 0)
        #expect(harness.toolOutputStore.fullOutput(for: toolID) == preview)
        #expect(harness.toolOutputStore.hasPreviewOnlyOutput(for: toolID))
        #expect(!harness.toolOutputStore.hasCompleteOutput(for: toolID))
    }

    @Test func largeBashExpandStoresFirstWindowAsPreviewOnly() async {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let toolID = "tool-shell-first-window"
        let firstWindow = String(repeating: "a", count: 4096)
        let reportedBytes = ToolOutputSidecarHTTP.firstWindowBytes + 64 * 1024

        let shellConfig = makeTimelineConfiguration(
            items: [
                .toolCall(
                    id: toolID,
                    tool: "bash",
                    argsSummary: "command: python long.py",
                    outputPreview: "COMPLETE-TAIL\n",
                    outputByteCount: firstWindow.utf8.count,
                    isError: false,
                    isDone: true
                ),
            ],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: shellConfig, to: harness.collectionView)

        harness.coordinator._fetchToolOutputForTesting = { _, _ in
            ExpandedToolOutputFetch.Result(
                text: firstWindow,
                previewOnly: true,
                totalBytes: reportedBytes
            )
        }

        harness.coordinator.collectionView(
            harness.collectionView,
            didSelectItemAt: IndexPath(item: 0, section: 0)
        )

        #expect(harness.reducer.expandedItemIDs.contains(toolID))
        #expect(await waitForTimelineCondition(timeoutMs: 800) {
            await MainActor.run {
                harness.toolOutputStore.fullOutput(for: toolID) == firstWindow
            }
        })
        #expect(harness.toolOutputStore.fullOutput(for: toolID) == firstWindow)
        #expect(harness.toolOutputStore.hasPreviewOnlyOutput(for: toolID))
        #expect(!harness.toolOutputStore.hasCompleteOutput(for: toolID))
        #expect(harness.toolOutputStore.outputByteCount(for: toolID) == reportedBytes)
    }

    @Test func readToolWithUnknownByteCountStillFetchesFullOutputOnExpand() async {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let toolID = "tool-read-unknown-bytes"

        let readConfig = makeTimelineConfiguration(
            items: [
                .toolCall(
                    id: toolID,
                    tool: "read",
                    argsSummary: "path: src/main.swift",
                    outputPreview: "",
                    outputByteCount: 0,
                    isError: false,
                    isDone: true
                ),
            ],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: readConfig, to: harness.collectionView)

        harness.coordinator._fetchToolOutputForTesting = { _, _ in
            "full read output"
        }

        harness.coordinator.collectionView(
            harness.collectionView,
            didSelectItemAt: IndexPath(item: 0, section: 0)
        )

        #expect(harness.reducer.expandedItemIDs.contains(toolID))
        #expect(await waitForTimelineCondition(timeoutMs: 600) {
            await MainActor.run {
                harness.toolOutputStore.fullOutput(for: toolID) == "full read output"
            }
        })
    }

    @Test(arguments: ["read", "load_source"])
    func readToolRetriesFetchWhenStreamingInitiallyReturnsEmptyOutput(tool: String) async {
        actor Attempts {
            var value = 0
            func next() -> Int {
                value += 1
                return value
            }

            func current() -> Int { value }
        }

        let harness = makeTimelineHarness(sessionId: "session-a")
        harness.coordinator._toolOutputRetryDelayForTesting = 0.001
        let toolID = "tool-read-stream-retry"
        harness.toolArgsStore.setInputPresentation(ToolFileFactsFixture.readInput, for: toolID)
        harness.toolArgsStore.setOutputPresentation(.init(kind: "fileContent", provenance: "result"), for: toolID)
        let attempts = Attempts()

        let readConfig = makeTimelineConfiguration(
            items: [
                .toolCall(
                    id: toolID,
                    tool: tool,
                    argsSummary: "path: src/main.swift",
                    outputPreview: "",
                    outputByteCount: 0,
                    isError: false,
                    isDone: true
                ),
            ],
            isBusy: true,
            streamingAssistantID: "assistant-streaming",
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: readConfig, to: harness.collectionView)

        harness.coordinator._fetchToolOutputForTesting = { _, _ in
            let attempt = await attempts.next()
            return attempt == 1 ? "" : "full read output (retry)"
        }

        harness.coordinator.collectionView(
            harness.collectionView,
            didSelectItemAt: IndexPath(item: 0, section: 0)
        )

        #expect(harness.reducer.expandedItemIDs.contains(toolID))
        #expect(await waitForTimelineCondition(timeoutMs: 500) {
            await MainActor.run {
                harness.toolOutputStore.fullOutput(for: toolID) == "full read output (retry)"
            }
        })
        #expect(await attempts.current() >= 2)
    }

    @Test func programmaticExpandFetchesVisiblePreviewOnlyRowsWithoutOffScreenFanout() async throws {
        actor FetchRecorder {
            var fetchedIDs: [String] = []
            func record(_ id: String) { fetchedIDs.append(id) }
            func snapshot() -> [String] { fetchedIDs }
        }

        let windowed = makeWindowedTimelineHarness(sessionId: "session-expand-all")
        defer { windowed.window.isHidden = true }

        let recorder = FetchRecorder()
        let preview = String(repeating: "p", count: 256)
        let rowCount = 120
        let offScreenTopID = "tool-0"
        let visibleNonSidecarID = "tool-\(rowCount - 2)"
        let visibleSidecarID = "tool-\(rowCount - 1)"

        var events: [TraceEvent] = []
        for idx in 0..<rowCount {
            let callID = "tool-\(idx)"
            events.append(TraceEvent(
                id: callID,
                type: .toolCall,
                timestamp: "2026-01-01T00:\(String(format: "%02d", idx / 60)):\(String(format: "%02d", idx % 60))Z",
                tool: "bash",
                args: ["command": .string("cat file-\(idx).log")],
                toolCallId: callID
            ))
            events.append(TraceEvent(
                id: "res-\(idx)",
                type: .toolResult,
                timestamp: "2026-01-01T00:\(String(format: "%02d", idx / 60)):\(String(format: "%02d", idx % 60))Z",
                tool: "bash",
                output: preview,
                outputTruncated: true,
                outputTotalBytes: 20_000,
                toolCallId: callID,
                toolName: "bash",
                isError: false,
                outputAvailability: idx == rowCount - 1
                    ? ToolOutputAvailability(complete: false, totalBytes: 20_000, source: "sidecar")
                    : ToolOutputAvailability(complete: true)
            ))
        }
        windowed.reducer.loadSession(events)
        windowed.coordinator._fetchToolOutputForTesting = { _, toolCallId in
            await recorder.record(toolCallId)
            return ExpandedToolOutputFetch.Result(text: "FULL-\(toolCallId)")
        }

        windowed.applyReducerState()
        settleTimelineLayout(windowed.collectionView)

        // While collapsed, nothing fetches.
        #expect(await recorder.snapshot().isEmpty)
        #expect(windowed.reducer.toolOutputStore.hasPreviewOnlyOutput(for: visibleNonSidecarID))
        #expect(windowed.reducer.toolOutputStore.hasPreviewOnlyOutput(for: offScreenTopID))

        // Programmatic expand-all (e.g. extension toolsExpanded = true) fetches visible
        // non-sidecar preview-only rows without firing unbounded off-screen fetches.
        windowed.reducer.applyExtensionToolsExpanded(true)
        windowed.applyReducerState()
        settleTimelineLayout(windowed.collectionView)

        #expect(await waitForTimelineCondition(timeoutMs: 1_500) {
            await MainActor.run {
                windowed.reducer.toolOutputStore.fullOutput(for: visibleNonSidecarID) == "FULL-\(visibleNonSidecarID)"
                    && !windowed.reducer.toolOutputStore.hasPreviewOnlyOutput(for: visibleNonSidecarID)
            }
        })

        let fetchedBeforeScroll = Set(await recorder.snapshot())
        #expect(fetchedBeforeScroll.contains(visibleNonSidecarID))
        #expect(!fetchedBeforeScroll.contains(visibleSidecarID), "sidecar rows stay on their windowed preview")
        #expect(!fetchedBeforeScroll.contains(offScreenTopID), "off-screen rows must not fetch during expand-all")
        #expect(fetchedBeforeScroll.count < rowCount / 2)
        #expect(windowed.reducer.toolOutputStore.hasPreviewOnlyOutput(for: offScreenTopID))

        // Scrolling the far row into view fetches its complete output on demand.
        _ = try configuredTimelineCell(in: windowed.collectionView, item: 0)
        #expect(await waitForTimelineCondition(timeoutMs: 1_500) {
            await MainActor.run {
                windowed.reducer.toolOutputStore.fullOutput(for: offScreenTopID) == "FULL-\(offScreenTopID)"
                    && !windowed.reducer.toolOutputStore.hasPreviewOnlyOutput(for: offScreenTopID)
            }
        })
    }

    @Test func awaitsCompleteOutputStaysTrueDuringRetryAndClearsAfterTerminalFailureWithoutLooping() async throws {
        actor AttemptTracker {
            var count = 0
            func next() -> Int {
                count += 1
                return count
            }
            func current() -> Int { count }
        }

        let windowed = makeWindowedTimelineHarness(sessionId: "session-awaits-retry")
        defer { windowed.window.isHidden = true }

        let readID = "tool-read-preview"
        let readPreview = "preview line 1\n"
        windowed.coordinator._toolOutputRetryDelayForTesting = 0.08
        windowed.toolArgsStore.setInputPresentation(ToolFileFactsFixture.readInput, for: readID)
        windowed.toolArgsStore.setOutputPresentation(.init(kind: "fileContent", provenance: "result"), for: readID)
        windowed.toolOutputStore.replace(readPreview, for: readID, previewOnly: true, totalBytes: 12_000)

        let readItem = ChatItem.toolCall(
            id: readID,
            tool: "read",
            argsSummary: "path: src/app.swift",
            outputPreview: readPreview,
            outputByteCount: 12_000,
            isError: false,
            isDone: true
        )
        let readAttempts = AttemptTracker()
        windowed.coordinator._fetchToolOutputForTesting = { _, _ in
            let attempt = await readAttempts.next()
            return attempt == 1 ? "" : "complete file contents"
        }

        windowed.reducer.expandedItemIDs.insert(readID)
        windowed.applyItems([readItem], isBusy: false)
        settleTimelineLayout(windowed.collectionView)

        // Between attempt 1 (empty) and attempt 2 (retry), awaitsCompleteOutput must stay true.
        #expect(await waitForTimelineCondition(timeoutMs: 600) {
            let count = await readAttempts.current()
            let awaitingDuringBackoff = await MainActor.run {
                let config = windowed.coordinator.toolRowConfiguration(
                    itemID: readID,
                    item: readItem
                ) as? ToolTimelineRowConfiguration
                return windowed.coordinator._toolOutputLoadTaskCountForTesting == 0
                    && windowed.coordinator.toolOutputLoader.isLoading(readID)
                    && config?.awaitsCompleteOutput == true
            }
            return count == 1 && awaitingDuringBackoff
        })

        // Once retry succeeds, complete output lands and awaitsCompleteOutput clears.
        #expect(await waitForTimelineCondition(timeoutMs: 1_000) {
            await MainActor.run {
                let config = windowed.coordinator.toolRowConfiguration(
                    itemID: readID,
                    item: readItem
                ) as? ToolTimelineRowConfiguration
                return windowed.toolOutputStore.fullOutput(for: readID) == "complete file contents"
                    && !windowed.toolOutputStore.hasPreviewOnlyOutput(for: readID)
                    && config?.awaitsCompleteOutput == false
            }
        })

        // Terminal failure clears awaitsCompleteOutput and does not re-trigger an infinite loop.
        let failID = "tool-bash-fail"
        let failPreview = "first 4 KB\n"
        windowed.toolOutputStore.replace(failPreview, for: failID, previewOnly: true, totalBytes: 12_000)
        let failItem = ChatItem.toolCall(
            id: failID,
            tool: "bash",
            argsSummary: "command: cat big.log",
            outputPreview: failPreview,
            outputByteCount: 12_000,
            isError: false,
            isDone: true
        )
        let failAttempts = AttemptTracker()
        windowed.coordinator._fetchToolOutputForTesting = { _, _ in
            _ = await failAttempts.next()
            throw NSError(domain: "ToolOutputFetchTests", code: 500)
        }

        windowed.reducer.expandedItemIDs.insert(failID)
        windowed.applyItems([failItem], isBusy: false)
        settleTimelineLayout(windowed.collectionView)

        #expect(await waitForTimelineCondition(timeoutMs: 1_000) {
            let count = await failAttempts.current()
            let settled = await MainActor.run {
                let config = windowed.coordinator.toolRowConfiguration(
                    itemID: failID,
                    item: failItem
                ) as? ToolTimelineRowConfiguration
                return !windowed.coordinator.toolOutputLoader.isLoading(failID)
                    && config?.awaitsCompleteOutput == false
            }
            return count == 1 && settled
        })

        // Give the run loop a beat to verify reconfigureItem did not re-fire the fetch.
        try await Task.sleep(for: .milliseconds(50))
        #expect(await failAttempts.current() == 1)
    }

    @Test func failedPreviewFetchShowsRetryNoteOnBashRowAndRetryFetchesAgain() async throws {
        actor AttemptTracker {
            var count = 0
            var shouldFail = true
            func next() throws -> String {
                count += 1
                if shouldFail { throw NSError(domain: "ToolOutputFetchTests", code: 503) }
                return "FULL RETRIED BASH OUTPUT\n"
            }
            func allowSuccess() { shouldFail = false }
            func current() -> Int { count }
        }

        let windowed = makeWindowedTimelineHarness(sessionId: "session-preview-retry")
        defer { windowed.window.isHidden = true }

        let toolID = "tool-bash-preview-retry"
        let preview = "preview line\n"
        windowed.toolOutputStore.replace(preview, for: toolID, previewOnly: true, totalBytes: 20_480)
        let item = ChatItem.toolCall(
            id: toolID,
            tool: "bash",
            argsSummary: "command: cat big.log",
            outputPreview: preview,
            outputByteCount: 20_480,
            isError: false,
            isDone: true
        )
        let attempts = AttemptTracker()
        windowed.coordinator._fetchToolOutputForTesting = { _, _ in
            ExpandedToolOutputFetch.Result(text: try await attempts.next())
        }
        let configuration: @MainActor @Sendable () -> ToolTimelineRowConfiguration? = {
            windowed.coordinator.toolRowConfiguration(itemID: toolID, item: item) as? ToolTimelineRowConfiguration
        }

        windowed.reducer.expandedItemIDs.insert(toolID)
        windowed.applyItems([item], isBusy: false)
        settleTimelineLayout(windowed.collectionView)

        #expect(await waitForTimelineCondition(timeoutMs: 1_000) {
            let count = await attempts.current()
            let failed = await MainActor.run {
                configuration()?.previewOutputNote?.hasSuffix("Couldn't load full output · Tap to retry") == true
                    && configuration()?.awaitsCompleteOutput == false
                    && configuration()?.retryToolOutputFetch != nil
            }
            return count == 1 && failed
        })
        let failedConfig = try #require(configuration())
        #expect(!ToolTimelineRowFullScreenSupport.terminalTraceUpdate(configuration: failedConfig).isDone)
        // The note renders as a wrapped caption above the bash output, not appended to it.
        guard case .bash(_, let shown?, _) = failedConfig.expandedContent else {
            Issue.record("expected a bash row")
            return
        }
        #expect(shown == preview)
        #expect(failedConfig.previewOutputNote == "Output preview only (13 of 20480 bytes) · Couldn't load full output · Tap to retry")
        #expect(failedConfig.copyOutputText == preview)

        settleTimelineLayout(windowed.collectionView)
        let cell = try configuredTimelineCell(in: windowed.collectionView, item: 0)
        let row = try #require(
            ChatTimelineController.firstSubview(ofType: ToolTimelineRowContentView.self, in: cell.contentView)
        )
        #expect(!row.bashToolRowView.previewNoteContainer.isHidden)
        #expect(row.bashToolRowView.previewNoteLabel.text == failedConfig.previewOutputNote)
        #expect(row.bashToolRowView.previewNoteLabel.numberOfLines == 0)
        #expect(row.bashToolRowView.previewNoteContainer.frame.maxY <= row.bashToolRowView.outputContainer.frame.minY)
        let noteTap = try #require(
            row.bashToolRowView.previewNoteContainer.gestureRecognizers?
                .compactMap { $0 as? UITapGestureRecognizer }
                .first
        )
        #expect(row.gestureRecognizerShouldBegin(noteTap))

        await attempts.allowSuccess()
        failedConfig.retryToolOutputFetch?()
        #expect(configuration()?.previewOutputNote?.hasSuffix("Loading full output…") == true)

        #expect(await waitForTimelineCondition(timeoutMs: 1_000) {
            let count = await attempts.current()
            let completed = await MainActor.run {
                windowed.toolOutputStore.fullOutput(for: toolID) == "FULL RETRIED BASH OUTPUT\n"
                    && windowed.toolOutputStore.hasFetchedOutput(for: toolID)
                    && configuration()?.previewOutputNote == nil
            }
            return count == 2 && completed
        })
        settleTimelineLayout(windowed.collectionView)
        #expect(row.bashToolRowView.previewNoteContainer.isHidden)
    }

    @Test func failedPreviewFetchShowsRetryNoteOnNotebookRowAndRetryFetchesAgain() async throws {
        actor AttemptTracker {
            var count = 0
            var shouldFail = true
            func next() throws -> String {
                count += 1
                if shouldFail { throw NSError(domain: "ToolOutputFetchTests", code: 503) }
                return "match\nLAST MATCH\n"
            }
            func allowSuccess() { shouldFail = false }
            func current() -> Int { count }
        }

        let windowed = makeWindowedTimelineHarness(sessionId: "session-notebook-preview-retry")
        defer { windowed.window.isHidden = true }

        let toolID = "tool-grep-preview-retry"
        let preview = "match\n"
        windowed.toolArgsStore.set(["pattern": .string("match")], for: toolID)
        windowed.toolOutputStore.replace(preview, for: toolID, previewOnly: true, totalBytes: 20_480)
        let item = ChatItem.toolCall(
            id: toolID, tool: "grep", argsSummary: "pattern: match", outputPreview: preview,
            outputByteCount: 20_480, isError: false, isDone: true
        )
        let attempts = AttemptTracker()
        windowed.coordinator._fetchToolOutputForTesting = { _, _ in
            ExpandedToolOutputFetch.Result(text: try await attempts.next())
        }
        let configuration: @MainActor @Sendable () -> ToolTimelineRowConfiguration? = {
            windowed.coordinator.toolRowConfiguration(itemID: toolID, item: item) as? ToolTimelineRowConfiguration
        }
        let cell: @MainActor @Sendable () -> NotebookCellPlan? = {
            if case .notebook(let plan)? = configuration()?.expandedContent { return plan }
            return nil
        }

        windowed.reducer.expandedItemIDs.insert(toolID)
        windowed.applyItems([item], isBusy: false)
        settleTimelineLayout(windowed.collectionView)

        #expect(await waitForTimelineCondition(timeoutMs: 1_000) {
            let count = await attempts.current()
            let failed = await MainActor.run {
                cell()?.availabilityNote == "Output preview only (6 of 20480 bytes) · Couldn't load full output · Tap to retry"
                    && configuration()?.awaitsCompleteOutput == false
                    && configuration()?.retryToolOutputFetch != nil
            }
            return count == 1 && failed
        })
        let failedConfig = try #require(configuration())
        #expect(failedConfig.copyOutputText == preview)

        await attempts.allowSuccess()
        failedConfig.retryToolOutputFetch?()
        #expect(cell()?.availabilityNote == "Output preview only (6 of 20480 bytes) · Loading full output…")

        #expect(await waitForTimelineCondition(timeoutMs: 1_000) {
            let count = await attempts.current()
            let completed = await MainActor.run {
                guard let plan = cell(), case .stdout(let printed) = plan.output else { return false }
                return printed.contains("LAST MATCH") && plan.availabilityNote == nil
                    && configuration()?.retryToolOutputFetch == nil
            }
            return count == 2 && completed
        })
    }

    @Test func previewOnlyReadRowShowsTheNoteUntilTheWholeFileLands() async throws {
        actor AttemptTracker {
            var count = 0
            var shouldFail = true
            func next() throws -> String {
                count += 1
                if shouldFail { throw NSError(domain: "ToolOutputFetchTests", code: 503) }
                return "let whole = true\n"
            }
            func allowSuccess() { shouldFail = false }
            func current() -> Int { count }
        }

        let windowed = makeWindowedTimelineHarness(sessionId: "session-read-preview")
        defer { windowed.window.isHidden = true }

        let toolID = "tool-read-preview"
        let preview = "let part = 1\n"
        windowed.toolArgsStore.set(["path": .string("src/main.swift")], for: toolID)
        windowed.toolOutputStore.replace(preview, for: toolID, previewOnly: true, totalBytes: 20_480)
        let item = ChatItem.toolCall(
            id: toolID, tool: "read", argsSummary: "path: src/main.swift", outputPreview: preview,
            outputByteCount: 20_480, isError: false, isDone: true
        )
        let attempts = AttemptTracker()
        windowed.coordinator._fetchToolOutputForTesting = { _, _ in
            ExpandedToolOutputFetch.Result(text: try await attempts.next())
        }
        let configuration: @MainActor @Sendable () -> ToolTimelineRowConfiguration? = {
            windowed.coordinator.toolRowConfiguration(itemID: toolID, item: item) as? ToolTimelineRowConfiguration
        }
        let markdown: @MainActor @Sendable () -> String? = {
            if case .markdown(let text, _)? = configuration()?.expandedContent { return text }
            return nil
        }

        windowed.reducer.expandedItemIDs.insert(toolID)
        windowed.applyItems([item], isBusy: false)
        settleTimelineLayout(windowed.collectionView)

        #expect(await waitForTimelineCondition(timeoutMs: 1_000) {
            let count = await attempts.current()
            let failed = await MainActor.run {
                markdown()?.contains("Output preview only (13 of 20480 bytes) · Couldn't load full output · Tap to retry") == true
                    && configuration()?.retryToolOutputFetch != nil
            }
            return count == 1 && failed
        })

        await attempts.allowSuccess()
        try #require(configuration()).retryToolOutputFetch?()
        #expect(markdown()?.contains("Output preview only (13 of 20480 bytes) · Loading full output…") == true)

        #expect(await waitForTimelineCondition(timeoutMs: 1_000) {
            let count = await attempts.current()
            let restored = await MainActor.run {
                guard case .code(let text, _, _, _)? = configuration()?.expandedContent else { return false }
                return text.contains("let whole = true") && configuration()?.previewOutputNote == nil
            }
            return count == 2 && restored
        })
    }

    @Test func previewWithoutFetchCapabilityShowsThePlainNoteWithoutRetry() throws {
        let harness = makeTimelineHarness(sessionId: "session-no-fetch")
        let toolID = "tool-bash-no-fetch"
        harness.toolOutputStore.replace("preview line\n", for: toolID, previewOnly: true, totalBytes: 20_480)
        harness.reducer.expandedItemIDs.insert(toolID)
        let item = ChatItem.toolCall(
            id: toolID, tool: "bash", argsSummary: "command: cat big.log", outputPreview: "preview line\n",
            outputByteCount: 20_480, isError: false, isDone: true
        )
        harness.applyAndLayout(items: [item])
        let configuration = try #require(
            harness.coordinator.toolRowConfiguration(itemID: toolID, item: item) as? ToolTimelineRowConfiguration
        )
        #expect(configuration.previewOutputNote == "Output preview only (13 of 20480 bytes) · Full output unavailable")
        #expect(configuration.retryToolOutputFetch == nil)
        #expect(!configuration.awaitsCompleteOutput)
    }

}
