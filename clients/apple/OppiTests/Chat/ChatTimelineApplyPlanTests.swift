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

        func mutated(
            _ update: (inout ChatTimelineApplyPlan.StructuralState) -> Void
        ) -> ChatTimelineApplyPlan.StructuralState {
            var copy = previous
            update(&copy)
            return copy
        }

        #expect(!unchanged(next: mutated { $0.streamingAssistantID = "assistant-2" }))
        #expect(!unchanged(next: mutated { $0.showsWorkingIndicator = false }))
        #expect(!unchanged(next: mutated { $0.hiddenCount = 1 }))
        #expect(!unchanged(next: mutated { $0.hasOlderServerPage = false }))
        #expect(!unchanged(next: mutated { $0.extensionHiddenThinkingLabel = "Thought" }))
        #expect(!unchanged(next: mutated {
            $0.workLineByID = ["quiet-work-line:u1": QuietTimelineWorkLine(
                id: "quiet-work-line:u1",
                turnID: "u1",
                sourceItemIDs: ["tool-1"],
                buckets: [.init(kind: .tooling, count: 1)],
                isExpanded: false,
                isLive: true,
                liveStartedAt: nil
            )]
        }))
        #expect(!unchanged(next: mutated {
            $0.childTailByID = ["child-tail:7": ConversationChildTail(
                reference: ConversationChildReference(conversationId: 7, sessionId: "child", toolCallId: "sub-1"),
                lines: [.init(kind: .text, text: "working")]
            )]
        }))
        #expect(!unchanged(next: mutated {
            $0.liveStreamByID = ["live-stream:sim": TimelineLiveStreamTail(
                stream: ToolLiveStream(name: "sim", label: "Simulator"),
                serverID: "s1"
            )]
        }))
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

        let ids = reconfigureIDs()
        let expected: Set<String> = [
            "assistant-1",
            "tool-1",
            "agent-1",
            "quiet-work-line:w1",
            "child-tail:7",
            "live-stream:sim",
            "think-1"
        ]
        #expect(Set(ids) == expected)
        #expect(ids.count == expected.count)
        #expect(!reconfigureIDs(rowWidth: 350).contains("agent-1"))
    }

    @Test func reconfigureIncludesChangedWorkingRowLinesStillInPlan() {
        let timestamp = Date(timeIntervalSince1970: 0)
        let previousWorkLine = QuietTimelineWorkLine(
            id: "quiet-work-line:w0",
            turnID: "w0",
            sourceItemIDs: ["tool-0"],
            buckets: [.init(kind: .tooling, count: 1)],
            isExpanded: false,
            isLive: false,
            liveStartedAt: nil
        )
        let currentWorkLine = QuietTimelineWorkLine(
            id: "quiet-work-line:w1",
            turnID: "w1",
            sourceItemIDs: ["tool-1"],
            buckets: [.init(kind: .tooling, count: 1)],
            isExpanded: false,
            isLive: true,
            liveStartedAt: timestamp
        )
        let plan = ChatTimelineApplyPlan.build(
            rows: [.quietWork(previousWorkLine), .quietWork(currentWorkLine)],
            hiddenCount: 0,
            isBusy: true,
            showsWorkingIndicator: true,
            streamingAssistantID: nil
        )
        #expect(plan.workingRowLineID == currentWorkLine.id)

        let workLines = [previousWorkLine.id: previousWorkLine, currentWorkLine.id: currentWorkLine]
        func reconfigure(previousWorkingRowLineID: String?) -> [String] {
            plan.reconfigureIDs(
                toolArgsChangedIDs: [],
                kindChangedIDs: [],
                previousWorkingRowLineID: previousWorkingRowLineID,
                assistantPresentationChanged: false,
                timelineBusyChanged: false,
                streamingAssistantID: nil,
                previousStreamingAssistantID: nil,
                liveRowsChanged: [],
                askRecapChangedIDs: [],
                expandedChanged: [],
                rowWidth: 390,
                previousFoldDecisionRowWidth: 390,
                previousWorkLineByID: workLines,
                workLineByID: workLines,
                previousChildTailByID: [:],
                childTailByID: [:],
                previousLiveStreamByID: [:],
                liveStreamByID: [:],
                extensionHiddenThinkingLabel: nil,
                previousHiddenThinkingLabel: nil
            )
        }

        let bothKept = reconfigure(previousWorkingRowLineID: previousWorkLine.id)
        #expect(Set(bothKept) == [previousWorkLine.id, currentWorkLine.id])
        #expect(bothKept.count == 2)

        let droppedPrevious = reconfigure(previousWorkingRowLineID: "quiet-work-line:gone")
        #expect(Set(droppedPrevious) == [currentWorkLine.id])
        #expect(droppedPrevious.count == 1)

        #expect(reconfigure(previousWorkingRowLineID: currentWorkLine.id).isEmpty)
    }

    @Test func reconfigureFallsBackToPreviousStreamingAssistantWhenBusyChanges() {
        let plan = ChatTimelineApplyPlan.build(
            items: [.assistantMessage(id: "assistant-1", text: "Done", timestamp: Date(timeIntervalSince1970: 0))],
            hiddenCount: 0,
            isBusy: false,
            streamingAssistantID: nil
        )
        func reconfigure(
            timelineBusyChanged: Bool,
            streamingAssistantID: String?,
            previousStreamingAssistantID: String?
        ) -> [String] {
            plan.reconfigureIDs(
                toolArgsChangedIDs: [],
                kindChangedIDs: [],
                previousWorkingRowLineID: plan.workingRowLineID,
                assistantPresentationChanged: false,
                timelineBusyChanged: timelineBusyChanged,
                streamingAssistantID: streamingAssistantID,
                previousStreamingAssistantID: previousStreamingAssistantID,
                liveRowsChanged: [],
                askRecapChangedIDs: [],
                expandedChanged: [],
                rowWidth: 390,
                previousFoldDecisionRowWidth: 390,
                previousWorkLineByID: [:],
                workLineByID: [:],
                previousChildTailByID: [:],
                childTailByID: [:],
                previousLiveStreamByID: [:],
                liveStreamByID: [:],
                extensionHiddenThinkingLabel: nil,
                previousHiddenThinkingLabel: nil
            )
        }

        let fallback = reconfigure(
            timelineBusyChanged: true,
            streamingAssistantID: nil,
            previousStreamingAssistantID: "assistant-1"
        )
        #expect(Set(fallback) == ["assistant-1"])
        #expect(fallback.count == 1)

        #expect(reconfigure(
            timelineBusyChanged: false,
            streamingAssistantID: nil,
            previousStreamingAssistantID: "assistant-1"
        ).isEmpty)

        let currentPreferred = reconfigure(
            timelineBusyChanged: true,
            streamingAssistantID: "assistant-2",
            previousStreamingAssistantID: "assistant-1"
        )
        #expect(Set(currentPreferred) == ["assistant-2"])
        #expect(currentPreferred.count == 1)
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
