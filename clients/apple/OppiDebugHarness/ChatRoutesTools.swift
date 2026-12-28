#if DEBUG
import Foundation

/// `CHAT_ROUTES_TOOLS=1`: the chat ends in a code mode script and a shell command, both finished and expanded.
enum ChatRoutesTools {
    /// `CHAT_ROUTES_EDIT=1`: the chat's server edits workspace files (every one is at version "1").
    static let edits = ProcessInfo.processInfo.environment["CHAT_ROUTES_EDIT"] == "1"
    static let serverInfo = Data(#"{"name":"preview","version":"1.0","uptime":1,"os":"darwin","arch":"arm64","hostname":"preview","nodeVersion":"22","piVersion":"1","configVersion":1,"capabilities":{"currentFiles":{"version":1},"workspaceFileEditing":{"version":1,"maxBytes":1048576}},"stats":{"workspaceCount":1,"activeSessionCount":0,"totalSessionCount":0,"skillCount":0,"modelCount":0}}"#.utf8)

    static let ids = ["chat-routes-script", "chat-routes-command"]

    @MainActor static func seed(_ events: inout [TraceEvent], in reducer: TimelineReducer) {
        guard ProcessInfo.processInfo.environment["CHAT_ROUTES_TOOLS"] == "1" else { return }
        reducer.expandedItemIDs.formUnion(ids)
        events += [
            call(ids[0], "codemode", ["code": "const files = await tools.read({ path: \"Sources\" });\nreturn files.length;"],
                 input: .init(fields: ["code": .init(role: "code", language: "javascript")]), display: .init(title: "Code mode", icon: "function")),
            result(ids[0], "codemode", "2 files"),
            call(ids[1], "bash", ["command": "npm run check:routes"], display: .init(title: "bash", icon: "terminal")),
            result(ids[1], "bash", "Checked 14 routes.\nAll of them answer."),
        ]
    }

    private static func call(
        _ id: String, _ tool: String, _ args: [String: JSONValue], input: ToolInputPresentation? = nil, display: ToolDisplay
    ) -> TraceEvent {
        TraceEvent(
            id: id, type: .toolCall, timestamp: "2026-10-15T18:00:00.000Z", tool: tool, args: args,
            inputPresentation: input, display: display
        )
    }

    private static func result(_ id: String, _ tool: String, _ output: String) -> TraceEvent {
        TraceEvent(
            id: "\(id)-result", type: .toolResult, timestamp: "2026-10-15T18:00:01.000Z", output: output,
            toolCallId: id, toolName: tool, isError: false
        )
    }
}
#endif
