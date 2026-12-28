import Foundation
import Testing
@testable import Oppi

/// The durable conversation stream against the server's fixtures
/// (`cd server && npm run protocol:fixtures:update` regenerates both).
@Suite("Conversation stream replica")
struct ConversationStreamTests {
    /// `protocol/conversation-stream.json` server examples, in the order the server built them.
    private static let serverSequence = [
        "snapshot", "update_append", "update_landing", "update_running_tool", "update_output_window",
        "update_queue", "update_partial", "update_hidden", "update_resume", "snapshot_after_compaction",
        "update_input_card", "update_script_running", "update_script_landing", "older",
        "update_fresh_start", "update_view_message", "update_card_actions", "update_plugin_message",
        "update_plugin_sender", "update_ask_suggestions",
    ]
    /// The live tail of conversation 5, a subagent of 3, on the same socket.
    private static let liveSequence = ["live_snapshot", "live_update"]
    /// Frames of a socket that attached with `previewBytes`, outside both sequences.
    private static let previewFrames = ["older_preview"]
    /// Of a chat whose server has things, outside them too.
    private static let thingFrames = ["older_things", "older_mcp_apps"]
    /// Pi Roam's own, with what a message's paths name (`NamedPathsTests`).
    private static let pathFrames = ["update_paths"]

    @Test func everyFixtureMessageDecodes() throws {
        let messages = try fixtureMessages()
        let serverKeys = messages.keys.filter { $0.hasPrefix("server.") }.map { String($0.dropFirst(7)) }
        #expect(Set(serverKeys) == Set(Self.serverSequence + Self.liveSequence + Self.previewFrames + Self.thingFrames + Self.pathFrames))
        for key in serverKeys {
            _ = try JSONDecoder().decode(ConversationStreamServerMessage.self, from: json(messages, "server.\(key)"))
        }
        let attach = try JSONDecoder().decode(ConversationStreamAttach.self, from: json(messages, "client.attach_resume"))
        #expect(attach == ConversationStreamAttach(conversationId: 3, afterEntryId: 11, requestId: "req-attach-2"))
        let bySession = try JSONDecoder().decode(ConversationStreamAttach.self, from: json(messages, "client.attach_by_session"))
        #expect(bySession.sessionId == "test-session-1")
        let older = try JSONDecoder().decode(ConversationStreamOlderRequest.self, from: json(messages, "client.older"))
        #expect(older == ConversationStreamOlderRequest(beforeEntryId: 11, limit: 100, requestId: "req-older-1"))
        // What the client sends round-trips to the same wire object.
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(older)) as? NSDictionary
        #expect(encoded == (messages["client.older"] as? NSDictionary))
        let live = ConversationStreamAttach(conversationId: 5, mode: .live, requestId: "req-attach-3")
        let detach = ConversationStreamDetach(conversationId: 5, requestId: "req-detach-1")
        let preview = ConversationStreamAttach(previewBytes: 16, requestId: "req-attach-4")
        for (key, message) in [
            ("client.attach_live", ClientMessage.conversationAttach(live)),
            ("client.detach", .conversationDetach(detach)),
            ("client.attach_preview", .conversationAttach(preview)),
            ("client.prompt_mentions", .prompt(
                message: "Does it get enough sun?", context: [PromptContextItem(thing: Self.plan)], requestId: "req-prompt-1", clientTurnId: "turn-1"
            )),
        ] {
            let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? NSDictionary
            #expect(wire == (messages[key] as? NSDictionary), "\(key)")
        }
    }

    /// A live tail replica holds only `pi.live` and `pi.inbox`, and no entries.
    @MainActor @Test func liveTailFramesApplyToTheirOwnReplica() throws {
        let messages = try fixtureMessages()
        let driver = ConversationStreamDriver(liveConversationId: 5)
        _ = driver.attachRequest(fresh: false)
        for key in Self.liveSequence {
            let frame = try JSONDecoder().decode(ConversationStreamServerMessage.self, from: json(messages, "server.\(key)"))
            #expect(frame.conversationId == 5)
            #expect(driver.receiveLive(frame) == .applied, "\(key)")
        }
        #expect(driver.replica.entries.isEmpty)
        #expect(Set(driver.replica.docs.keys) == ["pi.live", "pi.inbox"])
        let tool = try #require(driver.liveTail.tools.first)
        #expect(driver.liveTail.isRunning && tool.running && tool.output == "tick 1\ntick 2\n")
    }

    /// The chat's composer suggestions come from `oppi.extension-ui` on the replica, and go when
    /// the server takes them down.
    @MainActor @Test func composerSuggestionsFollowTheExtensionUIDocument() throws {
        let messages = try fixtureMessages()
        let driver = ConversationStreamDriver()
        let reducer = TimelineReducer()
        _ = driver.attachRequest(fresh: false)
        func receive(_ key: String) throws {
            let frame = try JSONDecoder().decode(ConversationStreamServerMessage.self, from: json(messages, "server.\(key)"))
            #expect(driver.receive(frame, into: reducer, presentationPaused: false) == .applied, "\(key)")
        }
        try receive("snapshot")
        #expect(driver.composerSuggestions == ComposerSuggestions(
            items: ["Run the tests", "Show me the diff"],
            requestId: nil
        ))
        for key in ["update_append", "update_landing", "update_running_tool", "update_output_window", "update_queue"] {
            try receive(key)
        }
        #expect(driver.composerSuggestions == ComposerSuggestions(
            items: ["Run the tests", "Show me the diff"],
            requestId: nil
        ))
        try receive("update_partial")
        try receive("update_hidden")
        try receive("update_resume")  // drops `oppi.extension-ui`
        #expect(driver.composerSuggestions.isEmpty)
        for key in [
            "snapshot_after_compaction", "update_input_card", "update_script_running",
            "update_script_landing", "older", "update_fresh_start", "update_view_message",
            "update_card_actions", "update_plugin_message", "update_plugin_sender", "update_ask_suggestions",
        ] {
            try receive(key)
        }
        #expect(driver.composerSuggestions == ComposerSuggestions(
            items: ["Use SQLite for local dev"],
            requestId: "ask-2"
        ))
    }

    /// Old App Store builds read `oppi.extension-ui.suggestions` strictly as an array of `{ text }`
    /// and ignore any sibling `suggestionsRequest` key. Replaying the regenerated fixtures through
    /// main's exact array-only reader must preserve turn-scoped suggestions unchanged and apply
    /// request-scoped frames without error.
    @Test func mainArrayOnlyReaderDecodesRegeneratedSuggestionsFixturesUnchanged() throws {
        let messages = try fixtureMessages()
        var replica = ConversationReplica()
        func mainArrayOnlyDecode(_ docs: [String: JSONValue]) -> [String] {
            let items = docs["oppi.extension-ui"]?.objectValue?["suggestions"]?.arrayValue ?? []
            return items.compactMap { $0.objectValue?["text"]?.stringValue }
        }

        let snapshot = try JSONDecoder().decode(ConversationStreamServerMessage.self, from: json(messages, "server.snapshot"))
        try replica.apply(snapshot)
        #expect(mainArrayOnlyDecode(replica.docs) == ["Run the tests", "Show me the diff"])
        #expect(replica.docs["oppi.extension-ui"]?.objectValue?["suggestionsRequest"] == nil)

        let askUpdate = try JSONDecoder().decode(ConversationStreamServerMessage.self, from: json(messages, "server.update_ask_suggestions"))
        try replica.apply(askUpdate)
        #expect(mainArrayOnlyDecode(replica.docs) == ["Use SQLite for local dev"])
        #expect(replica.docs["oppi.extension-ui"]?.objectValue?["suggestionsRequest"]?.stringValue == "ask-2")
    }

    /// A call parked on an answer (`sleeping`) or on its tasks (`waiting`) has started; only a
    /// `pending` call of a sequential round has not.
    @Test func liveTailCountsParkedCallsAsStarted() {
        func slot(_ id: String, _ status: String) -> JSONValue {
            .object(["callId": .string(id), "name": .string("ask"), "status": .string(status)])
        }
        var projector = ConversationLiveProjector()
        let tail = projector.tail(from: .object([
            "run": .object(["taskId": .number(1)]),
            "tools": .array([
                slot("a", "sleeping"), slot("b", "waiting"), slot("c", "running"), slot("d", "pending"),
            ]),
        ]))
        #expect(tail.tools.map(\.id) == ["a", "b", "c", "d"])
        #expect(tail.tools.map(\.running) == [true, true, true, false])
    }

    /// A foreground spawn parks its call (`sleeping`) while the child works: the parent still
    /// waits on that child, so its live tail belongs under the call's row.
    @Test func childIndexCountsAParkedSpawnAsWaitingOnItsChild() {
        func slot(_ id: String, _ status: String, conversationId: Int) -> JSONValue {
            .object([
                "callId": .string(id),
                "name": .string("subagent"),
                "status": .string(status),
                "details": .object(["conversationId": .number(Double(conversationId)), "sessionId": .string("child-\(conversationId)")]),
            ])
        }
        var index = ConversationChildIndex()
        index.updateLive(.object([
            "tools": .array([
                slot("a", "sleeping", conversationId: 5), slot("b", "waiting", conversationId: 6),
                slot("c", "running", conversationId: 7), slot("d", "pending", conversationId: 8),
            ]),
        ]))
        let children = index.children(limit: 4)
        #expect(children.map(\.toolCallId) == ["a", "b", "c", "d"])
        #expect(children.map(\.callIsRunning) == [true, true, true, false])
    }

    @MainActor
    @Test func fixtureFramesApplyInOrder() throws {
        let messages = try fixtureMessages()
        var replica = ConversationReplica()
        func apply(_ key: String) throws {
            try replica.apply(JSONDecoder().decode(ConversationStreamServerMessage.self, from: json(messages, "server.\(key)")))
        }
        func doc(_ kind: String, _ path: JSONPath...) -> JSONValue? {
            path.reduce(replica.docs[kind]) { value, key in
                switch key {
                case .key(let name): value?.objectValue?[name]
                case .index(let index): value?.arrayValue.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                }
            }
        }

        try apply("snapshot")
        #expect(replica.entries.map(\.id) == [8, 9, 10])
        #expect(replica.head == 0 && replica.hasOlder == false)
        #expect(replica.resumeCursor == 10 && replica.oldestEntryId == 8)
        #expect(doc("pi.live", "generation", "message", "content", 0, "text") == "There are")

        try apply("update_append")  // a
        #expect(doc("pi.live", "generation", "message", "content", 0, "text") == "There are two entries.")

        try apply("update_landing")  // d on object keys, s on a nested key
        #expect(replica.entries.map(\.id) == [8, 9, 10, 11])
        #expect(replica.docs["pi.live"] == .object([:]))
        #expect(doc("pi.usage", "models", "anthropic/claude-sonnet-4-5", "output") == 82)

        try apply("update_running_tool")  // s creating keys
        #expect(doc("pi.live", "tools", 0, "output") == "README.md\n")
        #expect(doc("pi.live", "toolCalls", "call-1", "outputPresentation", "kind") == "terminal")

        try apply("update_output_window")  // t then a
        #expect(doc("pi.live", "tools", 0, "output") == "src\n")

        try apply("update_queue")  // p, m, d on an array index, s inside an array
        #expect(doc("pi.inbox", "steering") == [["id": "32", "message": "second", "createdAt": 1_791_650_004_000]])
        #expect(doc("pi.inbox", "followUp", 0, "id") == "33")
        #expect(doc("pi.inbox", "followUp", 0, "attachments", 0, "name") == "notes.txt")
        #expect(doc("pi.inbox", "followUp", 1) == ["id": "31", "message": "first, edited", "createdAt": 1_791_650_003_000])
        #expect(doc("pi.inbox", "followUp")?.arrayValue?.count == 2)

        try apply("update_partial")
        #expect(replica.entries.map(\.id) == [8, 9, 10, 11, 13])
        try apply("update_hidden")
        #expect(replica.entries.last == ConversationEntryView(id: 13, kind: "pi.assistant", hidden: true))

        try apply("update_resume")  // r per document, null removes one; 12 goes before 13
        #expect(replica.entries.map(\.id) == [8, 9, 10, 11, 12, 13])
        #expect(replica.docs["pi.inbox"] == ["steering": [], "followUp": []])
        #expect(replica.docs["oppi.extension-ui"] == nil)
        #expect(Set(replica.docs.keys) == ["pi.live", "pi.inbox", "pi.agent", "pi.usage"])

        try apply("snapshot_after_compaction")
        #expect(replica.entries.map(\.id) == [20, 11, 12])
        #expect(replica.head == 20 && replica.hasOlder)
        #expect(replica.resumeCursor == 20 && replica.oldestEntryId == 11)

        try apply("update_input_card")
        #expect(replica.entries.map(\.id) == [20, 11, 12, 21])

        // A script's calls while it runs, then on its result with the same ids.
        try apply("update_script_running")
        var live = ConversationLiveProjector()
        let running = try #require(live.tail(from: replica.docs["pi.live"]).nestedCalls["call-2"])
        #expect(running.calls.map(\.status) == ["ok", "running"])
        #expect(running.calls[0].arguments == ["path": "README.md"])
        #expect(running.calls[1].startedAt == 1_791_650_007_100)
        // A child the script spawned tails under the script's own row while it waits on it.
        let spawned = ConversationChildReference(conversationId: 4, sessionId: "sess-scout", toolCallId: "call-2", callIsRunning: true)
        var children = ConversationChildIndex()
        children.updateLive(replica.docs["pi.live"])
        #expect(children.children(limit: 4) == [spawned])
        try apply("update_script_landing")
        // After a reload only the committed result names it, no longer waited on.
        children = ConversationChildIndex()
        children.reindex(replica.entries)
        children.updateLive(replica.docs["pi.live"])
        #expect(children.children(limit: 4) == [ConversationChildReference(conversationId: 4, sessionId: "sess-scout", toolCallId: "call-2")])
        #expect(live.tail(from: replica.docs["pi.live"]).nestedCalls.isEmpty)
        let landed = try #require(replica.entries.last?.toolResult?.nestedCalls)
        #expect(landed.calls.map(\.id) == running.calls.map(\.id))
        #expect(landed.calls.map(\.status) == ["ok", "ok"] && landed.complete)

        try apply("older")
        #expect(replica.entries.map(\.id) == [8, 9, 10, 20, 11, 12, 21, 22, 23])
        #expect(replica.hasOlder == false && replica.oldestEntryId == 8)

        // The committed rows, in the full trace's order: the compaction after what it kept.
        let trace = ConversationTraceProjector.traceEvents(from: replica.entries)
        #expect(trace.map(\.id) == ["8", "call-1", "result-10", "11-text-0", "12", "20", "21", "call-2", "result-23"])
        #expect(trace.map(\.type) == [
            .user, .toolCall, .toolResult, .assistant, .system, .compaction, .system, .toolCall, .toolResult,
        ])
        #expect(trace[8].nestedCalls == landed)
        #expect(trace[1].callSegments?.map(\.text) == ["$ ", "ls"])
        #expect(trace[1].outputPresentation?.kind == "terminal")
        #expect(trace[2].output == "README.md\nsrc\n")
        #expect(trace[5].text == "Context compacted: Listed files")
        #expect(trace[4].presentation?.output == nil)
        #expect(trace[6].presentation?.output == .init(kind: "terminal", entryId: "21", command: "npm test", truncated: nil))
        #expect(trace[6].text == "Background job 3\n\nnpm test\nResult: Exit 0")
        #expect(trace[6].timestamp == "2026-10-10T16:33:26.000Z")

        // A child's report says how its run ended; a fresh start shows its hand-off as a card,
        // never as the person's message.
        try apply("update_fresh_start")
        let fresh = ConversationTraceProjector.traceEvents(from: replica.entries).suffix(2)
        let report = try #require(fresh.first)
        #expect(report.type == .user && report.text == "Verdict: correct.")
        #expect(report.origin?.outcome == "done" && report.origin?.outcomeTitle == "Done")
        let reset = try #require(fresh.last)
        #expect(reset.id == "25" && reset.type == .system)
        #expect(reset.presentation?.title == "Fresh start" && reset.presentation?.status == "hand-off")
        #expect(reset.presentation?.body == "Notes: the release branch is cut.")

        // A view-origin message keeps its view origin, hides the model-only header via textOffset,
        // and projects to `.agentMessage` in the timeline — never `.userMessage`.
        try apply("update_view_message")
        let projectedAfterView = ConversationTraceProjector.traceEvents(from: replica.entries)
        let viewEvent = try #require(projectedAfterView.last)
        #expect(viewEvent.id == "26")
        #expect(viewEvent.type == .user)
        #expect(viewEvent.text == "Looks good: w12/a3")
        #expect(viewEvent.origin == MessageOrigin(
            kind: "view",
            sessionId: "test-session-1",
            name: "Work",
            intent: "message",
            view: "acme.work"
        ))
        let reducer = TimelineReducer()
        reducer.loadSession([viewEvent])
        #expect(reducer.items.count == 1)
        guard case .agentMessage(let itemId, let itemText, let itemOrigin, _) = reducer.items[0] else {
            Issue.record("Expected view message to project to .agentMessage, got \(reducer.items[0])")
            return
        }
        #expect(itemId == "26")
        #expect(itemText == "Looks good: w12/a3")
        #expect(itemOrigin == viewEvent.origin)
        #expect(itemOrigin.isView)

        // A card with actions: the failure card offers Switch model, a model picker by kind;
        // the switch's own card offers none.
        try apply("update_card_actions")
        let cards = Array(ConversationTraceProjector.traceEvents(from: replica.entries).suffix(3))
        // An answered question says what was picked, its picture and the remark.
        #expect(cards.last?.presentation?.answers == [.init(
            picked: ["Glass house"], remark: "Darker",
            file: ArtifactFile(kind: .picture, name: "house.png", size: 4_096, path: "art/house.png")
        )])
        let failure = try #require(cards.first)
        #expect(failure.id == "27" && failure.presentation?.title == "Run failed")
        #expect(failure.presentation?.status == "429 RESOURCE_EXHAUSTED: quota exceeded")
        #expect(failure.presentation?.runnableActions == [
            .init(id: "switch-model", title: "Switch model\u{2026}", kind: TraceEventPresentation.Action.pickModel),
        ])
        let switched = cards[1]
        #expect(switched.presentation?.title == "Switched to claude-haiku-4-5")
        #expect(switched.presentation?.status == nil)
        #expect(switched.presentation?.body?.hasPrefix("gemini-3-pro: 429") == true)
        #expect(switched.presentation?.runnableActions == [])

        // A plugin's message, then the same entry once more with the name its plugin gave: the
        // row the app has already is drawn anew, in its place.
        try apply("update_plugin_message")
        reducer.applyConversationCommitted(ConversationTraceProjector.traceEvents(from: replica.entries))
        let place = try #require(reducer.items.firstIndex { $0.id == "29" })
        let count = replica.entries.count
        try apply("update_plugin_sender")
        #expect(replica.entries.count == count)
        reducer.applyConversationCommitted(ConversationTraceProjector.traceEvents(from: replica.entries))
        guard case .agentMessage(_, let words, let sender, _) = reducer.items[place] else {
            Issue.record("Expected the plugin's message, got \(reducer.items[place])")
            return
        }
        #expect(words == "Look at the pear rows.")
        #expect(sender == MessageOrigin(
            kind: "view", sessionId: "test-session-1", name: "Morning report", intent: "message",
            view: "oppi.schedule", source: "Schedules", icon: .symbol("calendar")
        ))
    }

    /// An action of a kind this app does not know is not drawn: an older app ignores the
    /// field, and a newer server's kinds stay off until the app learns them.
    @Test func cardActionsOfUnknownKindsAreNotRunnable() throws {
        let data = Data(#"{"kind":"custom","title":"Run failed","accent":"error","at":1,"actions":[{"id":"a","title":"Open","kind":"openSomething"},{"id":"r1","title":"Review Request","kind":"reviewRequest"},{"id":"switch-model","title":"Switch model…","kind":"pickModel"}]}"#.utf8)
        let card = try JSONDecoder().decode(ConversationEntryCard.self, from: data)
        let event = ConversationTraceProjector.traceEvents(from: [
            ConversationEntryView(id: 7, kind: "oppi.failure", card: card),
        ])
        #expect(event.first?.presentation?.runnableActions.map(\.id) == ["r1", "switch-model"])
    }

    /// A user entry's stored image block projects to `media`, not to inline bytes, and an
    /// image the server could not store stays a data URI in the text.
    @Test func userEntryProjectionSplitsStoredImagesFromInlineFallback() throws {
        let content: JSONValue = .array([
            .object(["type": .string("text"), "text": .string("look at this")]),
            .object([
                "type": .string("image"),
                "mimeType": .string("image/png"),
                "attachment": .object([
                    "kind": .string("image"),
                    "id": .string("att_user_abc"),
                    "mimeType": .string("image/png"),
                    "sessionId": .string("session-owner"),
                    "fileName": .string("user-image.png"),
                    "sizeBytes": .number(68),
                    "width": .number(1206),
                    "height": .number(2622),
                ]),
            ]),
            .object([
                "type": .string("image"),
                "data": .string("QUJD"),
                "mimeType": .string("image/jpeg"),
            ]),
        ])
        let entry = ConversationEntryView(
            id: 7,
            kind: "pi.user",
            model: [.object(["role": .string("user"), "content": content, "timestamp": .number(1_791_650_000_000)])]
        )

        let events = ConversationTraceProjector.traceEvents(from: [entry])
        let event = try #require(events.first)
        #expect(event.type == .user)
        #expect(event.text == "look at this\ndata:image/jpeg;base64,QUJD")
        let media = try #require(event.media)
        // One stored reference, then a placeholder for the image left inline in the text.
        #expect(media.count == 2)
        #expect(media[0].id == "att_user_abc")
        #expect(media[0].kind == "image")
        #expect(media[0].mimeType == "image/png")
        #expect(media[0].width == 1206)
        #expect(media[0].height == 2622)
        #expect(media[0].sessionId == "session-owner")
        #expect(media[1].id == nil)
        #expect(media[1].inline == true)
    }

    /// A message that mixes a stored image with one the server left inline keeps content order:
    /// the inline block is a placeholder in `media`, paired with its data URI by the reducer.
    @MainActor
    @Test func userEntryKeepsImageOrderAcrossAStoredAndInlineMix() throws {
        let content: JSONValue = .array([
            .object(["type": .string("text"), "text": .string("caption")]),
            .object([
                "type": .string("image"),
                "data": .string("QUJD"),
                "mimeType": .string("image/jpeg"),
            ]),
            .object([
                "type": .string("image"),
                "mimeType": .string("image/png"),
                "attachment": .object([
                    "kind": .string("image"),
                    "id": .string("att_user_second"),
                    "mimeType": .string("image/png"),
                ]),
            ]),
        ])
        let entry = ConversationEntryView(
            id: 7,
            kind: "pi.user",
            model: [.object(["role": .string("user"), "content": content, "timestamp": .number(1_791_650_000_000)])]
        )

        let event = try #require(ConversationTraceProjector.traceEvents(from: [entry]).first)
        #expect(event.text == "caption\ndata:image/jpeg;base64,QUJD")
        let media = try #require(event.media)
        #expect(media.count == 2)
        #expect(media[0].inline == true)
        #expect(media[0].id == nil)
        #expect(media[0].mimeType == "image/jpeg")
        #expect(media[1].id == "att_user_second")
        #expect(media[1].inline == nil)

        // The reducer shows the inline image first, then the stored one.
        let reducer = TimelineReducer()
        reducer.loadSession([event])
        guard case .userMessage(_, let text, let images, _, _) = reducer.items[0] else {
            Issue.record("Expected a user message row")
            return
        }
        #expect(text == "caption")
        #expect(images.count == 2)
        #expect(images[0].storedAttachmentID == nil)
        #expect(images[0].data == "QUJD")
        #expect(images[1].storedAttachmentID == "att_user_second")
    }

    @Test func userEntryWithOnlyAStoredImageStillProjectsARow() throws {
        let content: JSONValue = .array([
            .object([
                "type": .string("image"),
                "mimeType": .string("image/png"),
                "attachment": .object([
                    "kind": .string("image"),
                    "id": .string("att_user_abc"),
                    "mimeType": .string("image/png"),
                ]),
            ]),
        ])
        let entry = ConversationEntryView(
            id: 7,
            kind: "pi.user",
            model: [.object(["role": .string("user"), "content": content, "timestamp": .number(1_791_650_000_000)])]
        )

        let event = try #require(ConversationTraceProjector.traceEvents(from: [entry]).first)
        #expect(event.type == .user)
        #expect(event.text?.isEmpty == true)
        #expect(event.media?.map(\.id) == ["att_user_abc"])
    }

    /// A cache miss the server derived from history shows after the answer that paid.
    @MainActor
    @Test func cacheMissEntryShowsAfterItsAnswer() throws {
        let noticeID = "cache-miss:1791650000000:anthropic/claude-sonnet"
        let text = "Cache miss after 7m idle: 100k tokens re-billed (~$1.00)"
        let answer = ConversationEntryView(
            id: 4,
            kind: "pi.assistant",
            model: [.object([
                "role": .string("assistant"),
                "content": .array([.object(["type": .string("text"), "text": .string("done")])]),
                "timestamp": .number(1_791_650_000_000),
            ])],
            cacheMiss: ConversationCacheMiss(id: noticeID, message: text)
        )
        let events = ConversationTraceProjector.traceEvents(from: [answer])
        #expect(events.map(\.type) == [.assistant, .system])

        let reducer = TimelineReducer()
        reducer.applyConversationCommitted(events)
        #expect(reducer.items.count == 2)
        guard case .cacheMiss(let id, let message) = reducer.items[1] else {
            Issue.record("Expected the notice after the answer, got \(reducer.items[1])")
            return
        }
        #expect(id == noticeID)
        #expect(message == text)
    }

    @Test func framesForAnotherConversationAndMissingPathsThrow() throws {
        var replica = ConversationReplica()
        try replica.apply(.snapshot(.init(conversationId: 3, head: 0, hasOlder: false, entries: [], docs: ["d": ["a": "x"]])))
        #expect(throws: ConversationReplica.ApplyError.conversationMismatch(expected: 3, received: 4)) {
            try replica.apply(.update(.init(conversationId: 4)))
        }
        #expect(throws: ConversationReplica.ApplyError.unresolvablePath([.key("b")])) {
            try replica.apply(.update(.init(conversationId: 3, docs: ["d": [.append([.key("b")], "y")]])))
        }
        #expect(throws: ConversationReplica.ApplyError.unresolvablePath([.key("a")])) {
            try replica.apply(.update(.init(conversationId: 3, docs: ["missing": [.set([.key("a")], 1)]])))
        }
    }

    /// The server's preview of a result becomes a preview-only trace event with the whole size.
    @Test func previewedResultProjectsAsAPreview() throws {
        let messages = try fixtureMessages()
        let frame = try JSONDecoder().decode(ConversationStreamServerMessage.self, from: json(messages, "server.older_preview"))
        guard case .older(let page) = frame else { Issue.record("not an older page"); return }
        let event = try #require(ConversationTraceProjector.traceEvents(from: page.entries).first { $0.type == .toolResult })
        #expect(event.output == "line 1\nline 2\nli")
        #expect(event.outputTruncated == true && event.outputTotalBytes == 27)
        #expect(event.resultSegments == [StyledSegment(text: "4 lines", style: .muted)])
    }

    private static let plan = ThingCard(
        title: "Garden plan", symbol: "rectangle.3.group", type: "Board", link: "oppi://thing/board-1?server=sha256:orchard"
    )

    /// A thing a message mentions, and the one something was sent from.
    @Test func thingsInAChatProjectToTheirCards() throws {
        let frame = try JSONDecoder().decode(ConversationStreamServerMessage.self, from: json(try fixtureMessages(), "server.older_things"))
        guard case .older(let page) = frame else { Issue.record("not an older page"); return }
        let events = ConversationTraceProjector.traceEvents(from: page.entries)
        #expect(events.map(\.text) == ["Does it get enough sun?", "Ann\n\nLook at the left bed."])
        var (mentioned, sentFrom) = (Self.plan, Self.plan)
        (mentioned.still, sentFrom.still) = ("image-30-0-2", "image-31-0-1")
        #expect(events.first?.context?.compactMap(\.thing) == [mentioned])
        #expect(events.last?.presentation?.thing == sentFrom)
    }

    /// `protocol/conversation-stream-golden.json`: every frame one client received for a real
    /// Harness conversation, and that conversation's mobile trace. Replaying the frames and
    /// projecting the replica must give exactly the trace the timeline loads today.
    @Test func goldenFramesProjectToTheServerTrace() throws {
        struct Golden: Decodable {
            let frames: [ConversationStreamServerMessage]
            let trace: [TraceEvent]
        }
        let golden = try JSONDecoder().decode(Golden.self, from: ProtocolFixtures.data("conversation-stream-golden.json"))
        var replica = ConversationReplica()
        for frame in golden.frames { try replica.apply(frame) }
        #expect(replica.hasOlder == false)

        // The fixture must cover what it claims to: guard against a vacuous regeneration.
        let types = Set(golden.trace.map(\.type))
        #expect(types == [.user, .assistant, .thinking, .toolCall, .toolResult, .system, .compaction])
        #expect(golden.trace.contains { $0.type == .toolResult && $0.isError == true })
        // A user photo is a stored attachment reference, not inline bytes.
        #expect(golden.trace.contains {
            $0.type == .user && $0.media?.contains { $0.kind == "image" } == true
        })
        #expect(golden.trace.contains { $0.type == .user && $0.text?.contains("data:image/") == true } == false)
        let sentEntries = golden.frames.flatMap { frame -> [ConversationEntryView] in
            switch frame {
            case .snapshot(let snapshot): return snapshot.entries
            case .update(let update): return update.entries ?? []
            case .older(let page): return page.entries
            }
        }
        #expect(sentEntries.contains { entry in
            let content = entry.model?.first?.objectValue?["content"]?.arrayValue
            return content?.contains { block in
                block.objectValue?["type"]?.stringValue == "image"
                    && block.objectValue?["attachment"]?.objectValue?["id"]?.stringValue != nil
                    && block.objectValue?["data"] == nil
            } == true
        })
        #expect(golden.trace.contains { $0.presentation?.output != nil })
        #expect(golden.trace.contains { $0.type == .toolCall && $0.callSegments != nil && $0.outputPresentation?.kind == "terminal" })
        #expect(golden.frames.contains { if case .older(let page) = $0 { !page.entries.isEmpty } else { false } })
        #expect(golden.frames.contains { if case .snapshot(let snapshot) = $0 { snapshot.head != 0 } else { false } })

        let projected = ConversationTraceProjector.traceEvents(from: replica.entries)
        #expect(projected.map(\.id) == golden.trace.map(\.id))
        for (event, expected) in zip(projected, golden.trace) {
            #expect(event == expected, "\(expected.id)")
        }
    }

    // MARK: - Fixtures

    private enum JSONPath: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
        case key(String)
        case index(Int)
        init(stringLiteral value: String) { self = .key(value) }
        init(integerLiteral value: Int) { self = .index(value) }
    }

    private func fixtureMessages() throws -> [String: Any] {
        let data = try ProtocolFixtures.data("conversation-stream.json")
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(root["messages"] as? [String: Any])
    }

    private func json(_ messages: [String: Any], _ key: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: try #require(messages[key]))
    }
}
