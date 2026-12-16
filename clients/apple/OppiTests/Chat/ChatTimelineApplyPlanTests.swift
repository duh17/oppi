import Foundation
import Testing
@testable import Oppi

@Suite("ChatTimelineApplyPlan")
@MainActor
struct ChatTimelineApplyPlanTests {
    @Test func planAddsLoadMoreAndWorkingIndicatorAroundDedupedItems() {
        let first = ChatItem.systemEvent(id: "dup", message: "first")
        let middle = ChatItem.error(id: "middle", message: "middle")
        let second = ChatItem.systemEvent(id: "dup", message: "second")

        let plan = ChatTimelineApplyPlan.build(
            items: [first, middle, second],
            hiddenCount: 3,
            isBusy: true,
            streamingAssistantID: nil
        )

        #expect(plan.nextIDs == [
            ChatTimelineController.loadMoreID,
            "middle",
            "dup",
            ChatTimelineController.workingIndicatorID,
        ])
        #expect(plan.nextItemByID["dup"] == second)
        #expect(plan.nextItemByID["middle"] == middle)
    }

    @Test func planKeepsLoadMoreAvailableWhenOnlyServerPagesRemain() {
        let plan = ChatTimelineApplyPlan.build(
            items: [.assistantMessage(id: "assistant-1", text: "hi", timestamp: Date())],
            hiddenCount: 0,
            hasOlderServerPage: true,
            isBusy: false,
            streamingAssistantID: nil
        )

        #expect(plan.nextIDs == [
            ChatTimelineController.loadMoreID,
            "assistant-1",
        ])
    }

    @Test func planIncludesWorkingIndicatorWhileAssistantIsStreaming() {
        let plan = ChatTimelineApplyPlan.build(
            items: [.assistantMessage(id: "assistant-1", text: "hi", timestamp: Date())],
            hiddenCount: 0,
            isBusy: true,
            streamingAssistantID: "assistant-1"
        )

        #expect(plan.nextIDs == [
            "assistant-1",
            ChatTimelineController.workingIndicatorID,
        ])
    }

    @Test func quietWorkRowsKeepSyntheticIdentityAndReportRemovedRows() {
        let workLine = QuietTimelineWorkLine(
            id: "quiet-work-line:u1",
            turnID: "u1",
            sourceItemIDs: ["think-1", "tool-1"],
            buckets: [.init(kind: .tooling, count: 1)],
                        isExpanded: false,
            isLive: false,
            liveStartedAt: nil
        )
        let rows: [TimelineDisplayRow] = [
            .quietWork(workLine),
            .item(.assistantMessage(id: "assistant-1", text: "done", timestamp: Date()))
        ]

        let plan = ChatTimelineApplyPlan.build(
            rows: rows,
            hiddenCount: 2,
            isBusy: true,
            showsWorkingIndicator: true,
            streamingAssistantID: nil
        ).withRemovedIDs(from: [
            "quiet-work-line:old",
            "assistant-1"
        ])

        #expect(plan.nextIDs == [
            ChatTimelineController.loadMoreID,
            "quiet-work-line:u1",
            "assistant-1",
            ChatTimelineController.workingIndicatorID,
        ])
        #expect(plan.nextWorkLineByID[workLine.id] == workLine)
        #expect(plan.removedIDs == Set(["quiet-work-line:old"]))
    }

    @Test func removedIDsReflectItemsDroppedFromCurrentSnapshot() {
        let plan = ChatTimelineApplyPlan.build(
            items: [.systemEvent(id: "keep", message: "keep")],
            hiddenCount: 0,
            isBusy: false,
            streamingAssistantID: nil
        ).withRemovedIDs(from: ["drop", "keep"])

        #expect(plan.removedIDs == Set(["drop"]))
    }

    @Test func structuralFastPathRefusesAnyChangedApplyInput() {
        let previous = ChatTimelineApplyPlan.StructuralState(
            streamingAssistantID: "assistant-1",
            showsWorkingIndicator: true,
            hiddenCount: 2,
            hasOlderServerPage: true,
            extensionHiddenThinkingLabel: "Thinking"
        )
        func unchanged(
            displayRowsChanged: Bool = false,
            isBusy: Bool = true,
            previousIsBusy: Bool = true,
            next: ChatTimelineApplyPlan.StructuralState = previous,
            liveRowsChanged: Set<String> = [],
            expandedChanged: Set<String> = [],
            appearanceChanged: Bool = false
        ) -> Bool {
            ChatTimelineApplyPlan.isStructurallyUnchanged(
                displayRowsChanged: displayRowsChanged,
                isBusy: isBusy,
                previousIsBusy: previousIsBusy,
                previous: previous,
                next: next,
                liveRowsChanged: liveRowsChanged,
                expandedChanged: expandedChanged,
                appearanceChanged: appearanceChanged
            )
        }

        #expect(unchanged())
        #expect(!unchanged(displayRowsChanged: true))
        #expect(!unchanged(isBusy: false))
        #expect(!unchanged(liveRowsChanged: ["tool-1"]))
        #expect(!unchanged(expandedChanged: ["tool-1"]))
        #expect(!unchanged(appearanceChanged: true))

        var changedLabel = previous
        changedLabel.extensionHiddenThinkingLabel = "Thought"
        #expect(!unchanged(next: changedLabel))

        var changedWorkLine = previous
        changedWorkLine.workLineByID = ["quiet-work-line:u1": QuietTimelineWorkLine(
            id: "quiet-work-line:u1",
            turnID: "u1",
            sourceItemIDs: ["tool-1"],
            buckets: [.init(kind: .tooling, count: 1)],
            isExpanded: false,
            isLive: true,
            liveStartedAt: nil
        )]
        #expect(!unchanged(next: changedWorkLine))
    }

    @Test func changedMutableItemRefusesNoOpFastPath() {
        let tool = ChatItem.toolCall(
            id: "tool-1",
            tool: "bash",
            argsSummary: "echo hi",
            outputPreview: "hi",
            outputByteCount: 2,
            isError: false,
            isDone: false
        )
        let changedTool = ChatItem.toolCall(
            id: "tool-1",
            tool: "bash",
            argsSummary: "echo hi",
            outputPreview: "hi there",
            outputByteCount: 8,
            isError: false,
            isDone: false
        )
        let assistant = ChatItem.assistantMessage(
            id: "assistant-1",
            text: "Done",
            timestamp: Date(timeIntervalSince1970: 0)
        )
        let items = [assistant, tool]

        #expect(!ChatTimelineApplyPlan.hasChangedMutableItem(
            items: items,
            itemByID: ["tool-1": tool],
            streamingAssistantID: "assistant-1",
            toolArgsChangedIDs: []
        ))
        #expect(ChatTimelineApplyPlan.hasChangedMutableItem(
            items: [assistant, changedTool],
            itemByID: ["tool-1": tool],
            streamingAssistantID: "assistant-1",
            toolArgsChangedIDs: []
        ))
        #expect(ChatTimelineApplyPlan.hasChangedMutableItem(
            items: items,
            itemByID: [:],
            streamingAssistantID: "assistant-1",
            toolArgsChangedIDs: []
        ))
        #expect(ChatTimelineApplyPlan.hasChangedMutableItem(
            items: items,
            itemByID: ["tool-1": tool],
            streamingAssistantID: "assistant-1",
            toolArgsChangedIDs: ["tool-1"]
        ))
    }

    @Test func fullApplyReconfigureSetCoversKeptPayloadAndFoldChanges() {
        let timestamp = Date(timeIntervalSince1970: 0)
        let workLine = QuietTimelineWorkLine(
            id: "quiet-work-line:w1",
            turnID: "w1",
            sourceItemIDs: ["tool-1"],
            buckets: [.init(kind: .tooling, count: 2)],
            isExpanded: false,
            isLive: true,
            liveStartedAt: timestamp
        )
        let plan = ChatTimelineApplyPlan.build(
            rows: [
                .quietWork(workLine),
                .item(.assistantMessage(id: "assistant-1", text: "Done", timestamp: timestamp)),
                .item(.toolCall(
                    id: "tool-1",
                    tool: "bash",
                    argsSummary: "echo hi",
                    outputPreview: "hi",
                    outputByteCount: 2,
                    isError: false,
                    isDone: true
                )),
                .item(.agentMessage(
                    id: "agent-1",
                    text: "Report",
                    origin: MessageOrigin(kind: "session", sessionId: "child", name: "Child", intent: "report"),
                    timestamp: timestamp
                )),
                .item(.thinking(id: "think-1", preview: "Thinking", hasMore: false))
            ],
            hiddenCount: 0,
            isBusy: true,
            showsWorkingIndicator: true,
            streamingAssistantID: nil
        )
        let oldWorkLine = QuietTimelineWorkLine(
            id: workLine.id,
            turnID: workLine.turnID,
            sourceItemIDs: workLine.sourceItemIDs,
            buckets: [.init(kind: .tooling, count: 1)],
            isExpanded: false,
            isLive: true,
            liveStartedAt: timestamp
        )
        let oldTail = ConversationChildTail(
            reference: ConversationChildReference(conversationId: 7, sessionId: "child", toolCallId: "sub-1"),
            lines: [.init(kind: .text, text: "working")]
        )
        let newTail = ConversationChildTail(
            reference: oldTail.reference,
            lines: [.init(kind: .text, text: "done")]
        )
        let oldStream = TimelineLiveStreamTail(
            stream: ToolLiveStream(name: "sim", label: "Simulator"),
            serverID: "old"
        )
        let newStream = TimelineLiveStreamTail(
            stream: oldStream.stream,
            serverID: "new"
        )
        func reconfigureIDs(rowWidth: CGFloat = 390) -> [String] {
            plan.reconfigureIDs(
                toolArgsChangedIDs: [],
                kindChangedIDs: [],
                previousWorkingRowLineID: plan.workingRowLineID,
                assistantPresentationChanged: false,
                timelineBusyChanged: false,
                streamingAssistantID: nil,
                previousStreamingAssistantID: nil,
                liveRowsChanged: ["assistant-1", "gone-live"],
                askRecapChangedIDs: [],
                expandedChanged: ["tool-1", "gone-expanded"],
                rowWidth: rowWidth,
                previousFoldDecisionRowWidth: 350,
                previousWorkLineByID: [oldWorkLine.id: oldWorkLine],
                workLineByID: [workLine.id: workLine],
                previousChildTailByID: ["child-tail:7": oldTail],
                childTailByID: ["child-tail:7": newTail],
                previousLiveStreamByID: ["live-stream:sim": oldStream],
                liveStreamByID: ["live-stream:sim": newStream],
                extensionHiddenThinkingLabel: "Thought",
                previousHiddenThinkingLabel: "Thinking"
            )
        }

        #expect(reconfigureIDs() == [
            "assistant-1",
            "tool-1",
            "agent-1",
            "quiet-work-line:w1",
            "child-tail:7",
            "live-stream:sim",
            "think-1"
        ])
        #expect(!reconfigureIDs(rowWidth: 350).contains("agent-1"))
    }

    @Test func workLineCountChangesReconfigureExistingSyntheticIDs() {
        func line(toolCount: Int) -> QuietTimelineWorkLine {
            QuietTimelineWorkLine(
                id: "quiet-work-line:think-1",
                turnID: "think-1",
                sourceItemIDs: ["think-1"],
                buckets: [.init(kind: .tooling, count: toolCount)],
                                isExpanded: false,
                isLive: true,
                liveStartedAt: Date(timeIntervalSince1970: 1_000)
            )
        }
        let previous = ["quiet-work-line:think-1": line(toolCount: 1)]
        let next = ["quiet-work-line:think-1": line(toolCount: 2)]
        #expect(
            ChatTimelineApplyPlan.workLineReconfigureIDs(previous: previous, next: next)
                == ["quiet-work-line:think-1"]
        )
        #expect(ChatTimelineApplyPlan.workLineReconfigureIDs(previous: next, next: next).isEmpty)
    }
}
