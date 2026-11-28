import Foundation
import Testing
@testable import Oppi

@Suite("TimelineLiveStreamTail")
struct TimelineLiveStreamTailTests {
    private let timestamp = Date(timeIntervalSince1970: 0)

    private func tool(_ id: String) -> ChatItem {
        .toolCall(id: id, tool: "browser_click", argsSummary: "", outputPreview: "", outputByteCount: 0, isError: false, isDone: true)
    }

    private func liveStream(_ name: String, label: String? = nil) -> JSONValue {
        var stream: [String: JSONValue] = ["name": .string(name)]
        if let label { stream["label"] = .string(label) }
        return .object(["liveStream": .object(stream)])
    }

    @Test func readsTheStreamAToolResultNames() {
        #expect(ToolLiveStream.from(details: liveStream("browser", label: " Browser ")) == ToolLiveStream(name: "browser", label: "Browser"))
        // Without a label the stream's name is what it is called.
        #expect(ToolLiveStream.from(details: liveStream("sim-2")) == ToolLiveStream(name: "sim-2", label: "sim-2"))
        // A name the server would never take is no stream: no view tries to open it.
        #expect(ToolLiveStream.from(details: liveStream("../etc")) == nil)
        #expect(ToolLiveStream.from(details: liveStream("Browser")) == nil)
        #expect(ToolLiveStream.from(details: .object(["liveStream": .string("browser")])) == nil)
        #expect(ToolLiveStream.from(details: .object(["expandedText": .string("![x](stream:browser)")])) == nil)
        #expect(ToolLiveStream.from(details: nil) == nil)
    }

    @Test func showsEachStreamOfTheRunningTurnAfterTheNewestRowThatNamesIt() {
        let items: [ChatItem] = [
            .userMessage(id: "u1", text: "Earlier", timestamp: timestamp),
            tool("old"),
            .assistantMessage(id: "a1", text: "Done", timestamp: timestamp),
            .userMessage(id: "u2", text: "Watch me", timestamp: timestamp),
            tool("nav"),
            tool("plain"),
            tool("sim"),
            tool("click"),
        ]
        let details: [String: JSONValue] = [
            "old": liveStream("browser"),
            "nav": liveStream("browser", label: "Browser"),
            "sim": liveStream("sim", label: "Simulator"),
            "click": liveStream("browser", label: "Browser"),
        ]

        let tails = TimelineLiveStreamTail.tails(items: items, isBusy: true, serverID: "srv") { details[$0] }

        #expect(tails == [
            "click": TimelineLiveStreamTail(stream: ToolLiveStream(name: "browser", label: "Browser"), serverID: "srv"),
            "sim": TimelineLiveStreamTail(stream: ToolLiveStream(name: "sim", label: "Simulator"), serverID: "srv"),
        ])
        // A turn that is over shows none: its streams stopped with it.
        #expect(TimelineLiveStreamTail.tails(items: items, isBusy: false, serverID: "srv") { details[$0] }.isEmpty)
        // A running turn whose tools named no stream shows none of an earlier turn's.
        #expect(TimelineLiveStreamTail.tails(items: Array(items.prefix(4)), isBusy: true, serverID: "srv") { details[$0] }.isEmpty)
    }

    @Test func followsItsRowOrTheWorkLineThatFoldsItIn() {
        let items: [ChatItem] = [
            .userMessage(id: "u1", text: "Run", timestamp: timestamp),
            tool("nav"),
        ]
        let tail = TimelineLiveStreamTail(stream: ToolLiveStream(name: "browser", label: "Browser"), serverID: nil)

        func rowIDs(quiet: Bool, expanded: Set<String>) -> [String] {
            let rows = QuietTimelineProjection.make(
                items: items, isQuiet: quiet, isBusy: true, expandedTurnIDs: expanded, displayStyle: .icons,
                toolInspection: { item in
                    guard case .toolCall(_, let tool, _, let text, _, let error, let done) = item else { return nil }
                    return ToolContentDescriptorBuilder.inspect(tool: tool, outputPreview: text, isError: error, isDone: done,
                                                                context: .init(), includeOutput: false)
                },
                now: timestamp
            ).rows
            return TimelineDisplayRow.insertingLiveStreams(["nav": tail], into: rows).map(\.id)
        }

        #expect(rowIDs(quiet: false, expanded: []) == ["u1", "nav", "live-stream:browser"])
        #expect(rowIDs(quiet: true, expanded: []) == ["u1", "quiet-work-line:nav", "live-stream:browser"])
        #expect(rowIDs(quiet: true, expanded: ["nav"]) == ["u1", "quiet-work-line:nav", "nav", "live-stream:browser"])
    }
}
