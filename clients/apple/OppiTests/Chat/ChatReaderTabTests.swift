import Foundation
import Testing
import UIKit
@testable import Oppi

/// What a reader opened from the chat is called and drawn with as a tab (`ChatReaderPayload.tabTitle`, `tabImage`).
@Suite("Chat reader tab", .serialized)
@MainActor
struct ChatReaderTabTests {
    private struct Call {
        var tool: String
        var args: [String: JSONValue]
        var display: ToolDisplay?
        var input: ToolInputPresentation?
        var name: String
        var icon: IconRef
    }

    /// The tab has the icon the row draws and the name its server gives, whatever the tool.
    @Test func aToolRowHandsItsNameAndIconToItsReader() throws {
        let calls = [
            Call(tool: "bash", args: ["command": .string("git status")], name: "bash", icon: .role(.toolShell)),
            Call(
                tool: "codemode", args: ["code": .string("return 1")], display: ToolDisplay(title: "Code", icon: "function"),
                input: ToolInputPresentation(fields: ["code": .init(role: "code", language: "javascript")]),
                name: "Code", icon: .role(.toolScript)
            ),
            Call(
                tool: "acme__forecast", args: ["place": .string("Garden")],
                display: ToolDisplay(title: "forecast", group: "Acme", icon: "calendar"),
                name: "Acme \u{00B7} Forecast", icon: .symbol("calendar")
            ),
            Call(
                tool: "subagent__spawn", args: ["task": .string("Read the plan")],
                display: ToolDisplay(title: "Subagent", icon: "person.2"), name: "Subagent", icon: .symbol("person.2")
            ),
        ]
        for call in calls {
            let row = try row(call)
            #expect(row.configuration.glyph == call.icon)
            row.view.showFullScreenContent()
            let opened = try #require(row.opened(), "\(call.tool) opens its reader")
            #expect(opened.tabTitle == call.name)
            #expect(opened.tabImage == .chatIcon(call.icon))

            // A picture or a table in the row goes up from its own view.
            #expect(ChatReaderOpenLookup.open(.image(UIImage()), from: row.view.bashToolRowView))
            #expect(row.opened()?.tabTitle == call.name)
        }
    }

    @Test func aFileKeepsItsOwnNameAndIcon() throws {
        let read = Call(tool: "read", args: ["path": .string("Sources/App.swift")], name: "App.swift", icon: .role(.toolRead))
        let row = try row(read)
        row.view.showFullScreenContent()
        let opened = try #require(row.opened())
        #expect(opened.source?.name == "read")
        #expect(opened.tabTitle == "App.swift")
        #expect(opened.tabImage == .icon(.fileDocument))
        #expect(opened.stamped(with: nil).source?.name == "read", "the chat's stamp keeps it")
    }

    /// What no row names says what it is, never "File".
    @Test func everyKindWithoutARowHasAName() throws {
        func document(_ content: FullScreenCodeContent) -> ChatReaderPayload { .document(content: content) }
        let table = try #require(DocumentFamily(text: "a,b\n1,2", filePath: nil, format: ContentFormat(path: "t.csv", content: "a,b\n1,2")))
        let kinds: [(ChatReaderPayload, String, UIImage)] = [
            (document(.thinking(content: "Hm")), "Thinking", .chatIcon(.statusThinking)),
            (document(.terminal(content: "ok", command: nil)), "Output", .chatIcon(.toolShell)),
            (document(.code(content: "let a = 1", language: "Swift", filePath: nil, startLine: 1)), "Swift", .chatIcon(.fileCode)),
            (document(.markdown(content: "Hello", filePath: nil)), "Text", .icon(.fileDocument)),
            (document(.html(content: "<p>", filePath: nil)), "Page", .chatIcon(.fileCode)),
            (document(.latex(content: "x", filePath: nil)), "Formula", .icon(.fileDocument)),
            (document(.mermaid(content: "graph LR", filePath: nil)), "Diagram", .icon(.fileDocument)),
            (document(.document(table)), "Table", .chatIcon(.fileData)),
            (.image(UIImage()), "Image", .chatIcon(.fileImage)),
            (.imageData(Data(), mimeType: "image/png"), "Image", .chatIcon(.fileImage)),
        ]
        for (payload, name, image) in kinds {
            #expect(payload.tabTitle == name)
            #expect(payload.tabImage == image, "\(name)")
        }
    }

    private struct Row {
        let configuration: ToolTimelineRowConfiguration
        let view: ToolTimelineRowContentView
        let opened: () -> ChatReaderPayload?
        /// The row's cell lives as long as this.
        let harness: TimelineTestHarness
    }

    private func row(_ call: Call) throws -> Row {
        let harness = makeTimelineHarness(sessionId: "reader-tab-\(call.tool)")
        let id = "call"
        harness.toolArgsStore.set(call.args, for: id)
        if let display = call.display { harness.toolArgsStore.setDisplay(display, for: id) }
        if let input = call.input { harness.toolArgsStore.setInputPresentation(input, for: id) }
        harness.toolOutputStore.append("let a = 1", to: id)
        harness.reducer.expandedItemIDs.insert(id)
        var opened: ChatReaderPayload?
        harness.coordinator.apply(configuration: makeTimelineConfiguration(
            items: [.toolCall(id: id, tool: call.tool, argsSummary: "", outputPreview: "let a = 1", outputByteCount: 9, isError: false, isDone: true)],
            onOpenChatReader: { opened = $0 },
            sessionId: "reader-tab-\(call.tool)",
            reducer: harness.reducer, toolOutputStore: harness.toolOutputStore, toolArgsStore: harness.toolArgsStore,
            connection: harness.connection, scrollController: harness.scrollController, audioPlayer: harness.audioPlayer
        ), to: harness.collectionView)
        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        let configuration = try #require(cell.contentConfiguration as? ToolTimelineRowConfiguration)
        return Row(
            configuration: configuration, view: ToolTimelineRowContentView(configuration: configuration),
            opened: { opened }, harness: harness
        )
    }
}
