import Foundation
import Testing
@testable import Oppi

@Suite("QuietTimelineProjection")
struct QuietTimelineProjectionTests {
    private let timestamp = Date(timeIntervalSince1970: 0)

    @Test func finishedTurnFoldsSuccessfulWorkAndKeepsActionableRows() throws {
        let items: [ChatItem] = [
            .userMessage(id: "u1", text: "Inspect", timestamp: timestamp),
            .thinking(id: "think-1", preview: "private reasoning", hasMore: false, isDone: true),
            .toolCall(id: "tool-1", tool: "bash", argsSummary: "ls", outputPreview: "ok", outputByteCount: 2, isError: false, isDone: true),
            .toolCall(id: "tool-error", tool: "bash", argsSummary: "bad", outputPreview: "failed", outputByteCount: 6, isError: true, isDone: true),
            .toolCall(id: "ask-1", tool: "ask", argsSummary: "question", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            .error(id: "error-1", message: "Session error"),
            .cacheMiss(id: "cache-1", message: "Cached output unavailable"),
            .notice(id: "notice-1", message: "Live user notice"),
            .systemEvent(id: "system-1", message: "Model changed"),
            .audioClip(id: "audio-1", title: "Reply", fileURL: URL(fileURLWithPath: "/tmp/reply.m4a"), timestamp: timestamp),
            .assistantMessage(id: "a1", text: "Done", timestamp: timestamp),
        ]

        let projection = projectFixture(
            items: items,
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: []
        )

        #expect(projection.fullTimelineItemIDs == items.map(\.id))
        #expect(projection.rows.map(\.id) == [
            "u1", "quiet-work-line:think-1", "ask-1", "error-1",
            "cache-1", "notice-1", "system-1", "audio-1", "a1",
        ])
        let workLine = try #require(workLines(in: projection).first)
        #expect(workLine.sourceItemIDs == ["think-1", "tool-1", "tool-error"])
        #expect(workLine.buckets == [.init(kind: .terminal, count: 2)])
    }

    @Test func failedToolStaysInOneStripBetweenAssistantMessages() throws {
        let items: [ChatItem] = [
            .assistantMessage(id: "a0", text: "Starting", timestamp: timestamp),
            .toolCall(id: "bash-ok", tool: "bash", argsSummary: "true", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            .toolCall(id: "bash-failed", tool: "bash", argsSummary: "false", outputPreview: "exit 1", outputByteCount: 6, isError: true, isDone: true),
            .toolCall(id: "grep-1", tool: "grep", argsSummary: "needle", outputPreview: "match", outputByteCount: 5, isError: false, isDone: true),
            .assistantMessage(id: "a1", text: "Done", timestamp: timestamp),
        ]

        let collapsed = projectFixture(
            items: items,
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: []
        )
        let expanded = projectFixture(
            items: items,
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: ["bash-ok"]
        )

        #expect(collapsed.rows.map(\.id) == ["a0", "quiet-work-line:bash-ok", "a1"])
        let workLine = try #require(workLines(in: collapsed).first)
        #expect(workLine.sourceItemIDs == ["bash-ok", "bash-failed", "grep-1"])
        #expect(workLine.buckets == [
            .init(kind: .terminal, count: 2), .init(kind: .tooling, count: 1),
        ])
        #expect(!collapsed.rows.contains { $0.id == "bash-failed" })
        #expect(collapsed.renderedRowID(forSourceItemID: "bash-failed") == "quiet-work-line:bash-ok")
        #expect(expanded.rows.map(\.id) == [
            "a0", "quiet-work-line:bash-ok", "bash-ok", "bash-failed", "grep-1", "a1",
        ])
    }

    @MainActor
    @Test func thoughtWithNoStepsDrawsNoLine() throws {
        let settled = projectFixture(
            items: [
                .userMessage(id: "u1", text: "Just", timestamp: Date(timeIntervalSince1970: 1_000)),
                .thinking(id: "think-1", preview: "hidden", hasMore: false, isDone: true),
                .assistantMessage(id: "a1", text: "Just", timestamp: Date(timeIntervalSince1970: 1_001)),
            ],
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: []
        )
        // The reply follows its prompt at the app's own 8 pt row gap: no pill between them.
        #expect(settled.rows.map(\.id) == ["u1", "a1"])
        #expect(workLines(in: settled).isEmpty)
        #expect(settled.renderedRowID(forSourceItemID: "think-1") == nil)

        // While the turn runs, the working row still shows; the thought is just not a row.
        let live = projectFixture(
            items: [
                .assistantMessage(id: "a0", text: "Earlier", timestamp: Date(timeIntervalSince1970: 1_000)),
                .thinking(id: "think-live", preview: "hidden", hasMore: true, isDone: false),
            ],
            isQuiet: true,
            isBusy: true,
            expandedTurnIDs: []
        )
        #expect(live.rows.map(\.id) == ["a0"])
        #expect(workLines(in: live).isEmpty)
        let plan = ChatTimelineApplyPlan.build(rows: live.rows, hiddenCount: 0, isBusy: true, streamingAssistantID: nil)
        #expect(plan.nextIDs == ["a0", ChatTimelineController.workingIndicatorID])
    }

    /// Once its answers are recapped in their own bubble, an ask's call row is not
    /// drawn: the bubble names the questions. It still ends the work before it.
    @Test func answeredAskIsDrawnByItsRecapNotItsCallRow() throws {
        let items: [ChatItem] = [
            .userMessage(id: "u1", text: "Decide", timestamp: timestamp),
            .toolCall(id: "bash-1", tool: "bash", argsSummary: "ls", outputPreview: "ok", outputByteCount: 2, isError: false, isDone: true),
            .toolCall(id: "ask-1", tool: "ask", argsSummary: "scope", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            .userMessage(id: TimelineReducer.askAnswerItemID(toolCallID: "ask-1"), text: "**Q:** Scope?", timestamp: timestamp),
            .toolCall(id: "ask-2", tool: "ask", argsSummary: "still open", outputPreview: "", outputByteCount: 0, isError: false, isDone: false),
        ]
        let projection = projectFixture(items: items, isQuiet: true, isBusy: false, expandedTurnIDs: [])

        #expect(projection.rows.map(\.id) == [
            "u1", "quiet-work-line:bash-1", "ask-answer-ask-1", "ask-2",
        ])
        #expect(workLines(in: projection).map(\.sourceItemIDs) == [["bash-1"]])
        // A jump to the call lands on its answers; a folded or drawn item is its own target.
        #expect(projection.jumpTargetItemID(for: "ask-1") == "ask-answer-ask-1")
        #expect(projection.jumpTargetItemID(for: "bash-1") == "bash-1")
        #expect(projection.jumpTargetItemID(for: "ask-2") == "ask-2")
    }

    @Test func bucketSummaryGroupsBashAndOtherTools() throws {
        let projection = projectFixture(
            items: [
                .toolCall(id: "read-1", tool: "functions.read", argsSummary: "one", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
                .toolCall(id: "read-2", tool: "read", argsSummary: "two", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
                .toolCall(id: "bash-1", tool: "bash", argsSummary: "one", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
                .toolCall(id: "grep-1", tool: "grep", argsSummary: "one", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
                .toolCall(id: "mermaid-1", tool: "extensions/mermaid", argsSummary: "one", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            ],
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: []
        )

        let line = try #require(workLines(in: projection).first)
        #expect(line.buckets == [
            .init(kind: .read, count: 1),
            .init(kind: .terminal, count: 1), .init(kind: .tooling, count: 3),
        ])
    }

    @Test func editSummaryUsesStoredStatsWhenEveryEditHasArgs() throws {
        let argsByID: [String: [String: JSONValue]] = [
            "edit-1": editArgs(old: "old\nline", new: "new\nline\nextra"),
            "edit-2": editArgs(old: "remove", new: "replace"),
        ]
        let projection = projectFixture(
            items: [
                .toolCall(id: "edit-1", tool: "edit", argsSummary: "one", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
                .toolCall(id: "edit-2", tool: "edit", argsSummary: "two", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            ],
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: [],
            toolArgs: { argsByID[$0] }
        )

        let line = try #require(workLines(in: projection).first)
        #expect(line.buckets == [
            .init(kind: .edit, count: 2, editStats: .init(added: 3, removed: 2)),
        ])
    }

    @Test func editSummaryFallsBackToFileCountWhenAnyStatsAreMissing() throws {
        let projection = projectFixture(
            items: [
                .toolCall(id: "edit-1", tool: "edit", argsSummary: "one", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
                .toolCall(id: "edit-2", tool: "edit", argsSummary: "two", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            ],
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: [],
            toolArgs: { id in id == "edit-1" ? editArgs(old: "a", new: "b") : nil }
        )

        let line = try #require(workLines(in: projection).first)
        #expect(line.buckets == [.init(kind: .edit, count: 2)])
    }

    @Test func eachAssistantBoundaryKeepsHistoricalStripsBetweenReplies() {
        let items: [ChatItem] = [
            .userMessage(id: "u1", text: "Run", timestamp: timestamp),
            .toolCall(id: "tool-1", tool: "bash", argsSummary: "one", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            .assistantMessage(id: "a1", text: "First", timestamp: timestamp),
            .thinking(id: "think-2", preview: "two", hasMore: false, isDone: true),
            .toolCall(id: "tool-2", tool: "read", argsSummary: "two", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            .assistantMessage(id: "a2", text: "Second", timestamp: timestamp),
        ]

        let projection = projectFixture(
            items: items,
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: []
        )

        #expect(projection.rows.map(\.id) == [
            "u1", "quiet-work-line:tool-1", "a1", "quiet-work-line:think-2", "a2",
        ])
        #expect(workLines(in: projection).allSatisfy { !$0.isLive })
    }

    @Test func visibleInterruptionsSplitGroupsAndDropAThoughtWithNoSteps() throws {
        let projection = projectFixture(
            items: [
                .userMessage(id: "u1", text: "Run", timestamp: timestamp),
                .thinking(id: "think-1", preview: "one", hasMore: false, isDone: true),
                .systemEvent(id: "system-1", message: "Model changed"),
                .toolCall(id: "tool-1", tool: "bash", argsSummary: "ls", outputPreview: "ok", outputByteCount: 2, isError: false, isDone: true),
                .assistantMessage(id: "a1", text: "Done", timestamp: timestamp),
            ],
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: []
        )

        // The visible row still splits the two stretches of work; the first has
        // only a thought, so it draws nothing.
        #expect(projection.rows.map(\.id) == ["u1", "system-1", "quiet-work-line:tool-1", "a1"])
        #expect(workLines(in: projection).map(\.sourceItemIDs) == [["tool-1"]])
    }

    @Test func expansionRestoresThinkingAndToolsForTheSelectedStrip() {
        let items: [ChatItem] = [
            .userMessage(id: "u1", text: "Run", timestamp: timestamp),
            .thinking(id: "think-1", preview: "one", hasMore: false, isDone: true),
            .toolCall(id: "tool-1", tool: "bash", argsSummary: "one", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            .assistantMessage(id: "a1", text: "Done", timestamp: timestamp),
        ]

        let collapsed = projectFixture(items: items, isQuiet: true, isBusy: false, expandedTurnIDs: [])
        let expanded = projectFixture(items: items, isQuiet: true, isBusy: false, expandedTurnIDs: ["think-1"])

        #expect(collapsed.rows.map(\.id) == ["u1", "quiet-work-line:think-1", "a1"])
        #expect(expanded.rows.map(\.id) == ["u1", "quiet-work-line:think-1", "think-1", "tool-1", "a1"])
    }

    @Test func childTailAppearsOnceAfterItsWorkLineOrItsToolRowWhenExpanded() {
        let items: [ChatItem] = [
            .userMessage(id: "u1", text: "Run", timestamp: timestamp),
            .toolCall(id: "sub-1", tool: "subagent", argsSummary: "spawn", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            .assistantMessage(id: "a1", text: "Done", timestamp: timestamp),
        ]
        let tail = ConversationChildTail(
            reference: ConversationChildReference(conversationId: 7, sessionId: "child", toolCallId: "sub-1", callIsRunning: true),
            lines: [.init(kind: .text, text: "working")]
        )
        let tails = ["sub-1": tail]

        func rowIDs(expanded: Set<String>) -> [String] {
            let rows = projectFixture(items: items, isQuiet: true, isBusy: false, expandedTurnIDs: expanded).rows
            return TimelineDisplayRow.insertingChildTails(tails, into: rows).map(\.id)
        }

        #expect(rowIDs(expanded: []) == ["u1", "quiet-work-line:sub-1", "child-tail:7", "a1"])
        #expect(rowIDs(expanded: ["sub-1"]) == ["u1", "quiet-work-line:sub-1", "sub-1", "child-tail:7", "a1"])
    }

    @Test func expandedStripRetainsIdentityWhenOlderPageStartsInsideItsGroup() throws {
        let currentPage: [ChatItem] = [
            .toolCall(id: "tool-5", tool: "bash", argsSummary: "five", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            .thinking(id: "think-6", preview: "six", hasMore: false, isDone: true),
            .assistantMessage(id: "a1", text: "Done", timestamp: timestamp),
        ]
        let before = projectFixture(
            items: currentPage,
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: ["tool-5"]
        )
        let after = projectFixture(
            items: [
                .assistantMessage(id: "a0", text: "Earlier", timestamp: timestamp),
                .thinking(id: "think-1", preview: "one", hasMore: false, isDone: true),
                .toolCall(id: "tool-2", tool: "read", argsSummary: "two", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            ] + currentPage,
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: ["tool-5"]
        )

        let beforeLine = try #require(workLines(in: before).first)
        let afterLine = try #require(workLines(in: after).first)
        #expect(afterLine.id == beforeLine.id)
        #expect(afterLine.turnID == "tool-5")
        #expect(afterLine.sourceItemIDs == ["think-1", "tool-2", "tool-5", "think-6"])
    }

    @Test func liveClockUsesPrecedingAssistantTimestamp() throws {
        let projection = projectFixture(
            items: [
                .assistantMessage(id: "a0", text: "Earlier", timestamp: Date(timeIntervalSince1970: 1_000)),
                .thinking(id: "think-1", preview: "hidden", hasMore: false, isDone: false),
                .toolCall(id: "bash-1", tool: "bash", argsSummary: "run", outputPreview: "", outputByteCount: 0, isError: false, isDone: false),
            ],
            isQuiet: true,
            isBusy: true,
            expandedTurnIDs: []
        )

        let line = try #require(workLines(in: projection).last)
        #expect(line.isLive)
        #expect(line.liveStartedAt == Date(timeIntervalSince1970: 1_000))
        #expect(line.conversationSummary(now: Date(timeIntervalSince1970: 1_007)) == "Working 7s · 1 step")
        #expect(line.conversationSummary(now: Date(timeIntervalSince1970: 1_075)) == "Working 1m 15s · 1 step")
        #expect(line.conversationSummary(now: Date(timeIntervalSince1970: 4_723)) == "Working 1h 2m 3s · 1 step")
    }

    @Test func historicalStripFreezesDurationBetweenAssistantTimestamps() throws {
        let projection = projectFixture(
            items: [
                .assistantMessage(id: "a0", text: "Earlier", timestamp: Date(timeIntervalSince1970: 1_000)),
                .toolCall(id: "bash-1", tool: "bash", argsSummary: "run", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
                .assistantMessage(id: "a1", text: "Later", timestamp: Date(timeIntervalSince1970: 1_037)),
            ],
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: []
        )

        let line = try #require(workLines(in: projection).first)
        #expect(!line.isLive)
        #expect(line.liveStartedAt == Date(timeIntervalSince1970: 1_000))
        #expect(line.intervalEndedAt == Date(timeIntervalSince1970: 1_037))
        #expect(line.conversationSummary(now: Date(timeIntervalSince1970: 9_999)) == "Worked 37s · 1 step")
    }

    @Test func trailingSettledStripFreezesDurationWithoutFollowingRow() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let settledAt = Date(timeIntervalSince1970: 1_012)
        let projection = projectFixture(
            items: [
                .userMessage(id: "u1", text: "Run", timestamp: start),
                .toolCall(id: "bash-1", tool: "bash", argsSummary: "run", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            ],
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: [],
            now: settledAt
        )

        let line = try #require(workLines(in: projection).first)
        #expect(!line.isLive)
        #expect(line.liveStartedAt == start)
        #expect(line.intervalEndedAt == settledAt)
        #expect(line.conversationSummary(now: Date(timeIntervalSince1970: 9_999)) == "Worked 12s \u{00B7} 1 step")
    }

    @Test func trailingSettledStripKeepsFrozenEndAcrossRemakes() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let items: [ChatItem] = [
            .userMessage(id: "u1", text: "Run", timestamp: start),
            .toolCall(id: "bash-1", tool: "bash", argsSummary: "run", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
        ]
        let first = projectFixture(
            items: items,
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: [],
            now: Date(timeIntervalSince1970: 1_012)
        )
        let firstLine = try #require(workLines(in: first).first)
        let firstEnd = try #require(firstLine.intervalEndedAt)

        let remade = projectFixture(
            items: items,
            isQuiet: true,
            isBusy: false,
            expandedTurnIDs: [],
            now: Date(timeIntervalSince1970: 9_999),
            settledEnds: first.settledEnds
        )
        let remadeLine = try #require(workLines(in: remade).first)
        #expect(remadeLine.intervalEndedAt == firstEnd)
        #expect(remadeLine.conversationSummary(now: Date(timeIntervalSince1970: 9_999)) == "Worked 12s \u{00B7} 1 step")
    }

    @Test func liveClockUsesPrecedingUserTimestampWhenNoAssistant() throws {
        let projection = projectFixture(
            items: [
                .userMessage(id: "u1", text: "First", timestamp: Date(timeIntervalSince1970: 2_003)),
                .toolCall(id: "bash-1", tool: "bash", argsSummary: "run", outputPreview: "", outputByteCount: 0, isError: false, isDone: false),
            ],
            isQuiet: true,
            isBusy: true,
            expandedTurnIDs: []
        )

        let line = try #require(workLines(in: projection).last)
        #expect(line.isLive)
        #expect(line.liveStartedAt == Date(timeIntervalSince1970: 2_003))
        #expect(line.conversationSummary(now: Date(timeIntervalSince1970: 2_007)) == "Working 4s · 1 step")
    }

    /// Opening the running turn's steps lists them under its row; the turn is
    /// still running, so the line stays live (and keeps its clock), not "Worked".
    @Test func expandedTrailingGroupStaysLiveWhileBusy() throws {
        let items: [ChatItem] = [
            .userMessage(id: "u1", text: "First", timestamp: Date(timeIntervalSince1970: 2_003)),
            .thinking(id: "think-1", preview: "plan", hasMore: false, isDone: true),
            .toolCall(id: "bash-1", tool: "bash", argsSummary: "run", outputPreview: "", outputByteCount: 0, isError: false, isDone: false),
        ]
        let projection = projectFixture(items: items, isQuiet: true, isBusy: true, expandedTurnIDs: ["think-1"])

        let line = try #require(workLines(in: projection).last)
        #expect(line.isExpanded)
        #expect(line.isLive)
        #expect(projection.rows.map(\.id).suffix(2) == ["think-1", "bash-1"])
    }

    @Test func busyVisibleInterruptionDoesNotRelightPreviousStrip() throws {
        let projection = projectFixture(
            items: [
                .userMessage(id: "u1", text: "One", timestamp: timestamp),
                .toolCall(id: "tool-1", tool: "bash", argsSummary: "one", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
                .assistantMessage(id: "a1", text: "First", timestamp: timestamp),
                .userMessage(id: "u2", text: "Two", timestamp: timestamp),
            ],
            isQuiet: true,
            isBusy: true,
            expandedTurnIDs: []
        )

        let line = try #require(workLines(in: projection).first)
        #expect(!line.isLive)
        #expect(line.liveStartedAt == timestamp)
    }

    @Test func renderWindowCoordinatesRemainSourceItemIDs() {
        let items: [ChatItem] = [
            .userMessage(id: "u1", text: "One", timestamp: timestamp),
            .thinking(id: "think-1", preview: "thinking", hasMore: false, isDone: true),
            .toolCall(id: "tool-1", tool: "read", argsSummary: "file", outputPreview: "", outputByteCount: 0, isError: false, isDone: true),
            .assistantMessage(id: "a1", text: "Done", timestamp: timestamp),
        ]
        let projection = projectFixture(items: items, isQuiet: true, isBusy: false, expandedTurnIDs: [])

        #expect(projection.rows(forRenderedItemIDs: ["think-1"]).map(\.id) == ["quiet-work-line:think-1"])
        #expect(projection.fullTimelineItemIDs == ["u1", "think-1", "tool-1", "a1"])
        #expect(projection.renderedRowID(forSourceItemID: "tool-1") == "quiet-work-line:think-1")
    }

    /// Named fixtures simulate the facts supplied by the server, not a production fallback.
    private func projectFixture(
        items: [ChatItem],
        isQuiet: Bool,
        isBusy: Bool,
        expandedTurnIDs: Set<String>,
        toolArgs: (String) -> [String: JSONValue]? = { _ in nil },
        now: Date = Date(),
        settledEnds: [String: Date] = [:]
    ) -> QuietTimelineProjection {
        QuietTimelineProjection.make(items: items, isQuiet: isQuiet, isBusy: isBusy,
            expandedTurnIDs: expandedTurnIDs,
            toolInspection: { item in
                guard case .toolCall(let id, let tool, _, let text, _, let error, let done) = item else { return nil }
                let output: ToolOutputPresentation? = [
                    "bash": .init(kind: "terminal"), "read": .init(kind: "fileContent", provenance: "result"),
                    "write": .init(kind: "fileContent", provenance: "requested"), "edit": .init(kind: "diffOfEdits"),
                    "ask": .init(kind: "interactive")
                ][tool]
                return ToolContentDescriptorBuilder.inspect(tool: tool, outputPreview: text, isError: error, isDone: done,
                    context: .init(args: toolArgs(id), inputPresentation: .init(fields: ["edits": .init(role: "edits")]), outputPresentation: output), includeOutput: false)
            }, now: now, settledEnds: settledEnds)
    }

    private func workLines(in projection: QuietTimelineProjection) -> [QuietTimelineWorkLine] {
        projection.rows.compactMap { row in
            guard case .quietWork(let line) = row else { return nil }
            return line
        }
    }

    private func editArgs(old: String, new: String) -> [String: JSONValue] {
        [
            "edits": .array([
                .object([
                    "oldText": .string(old),
                    "newText": .string(new),
                ]),
            ]),
        ]
    }
}
