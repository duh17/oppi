import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("ChatTimelineController")
@MainActor
struct ChatTimelineCoordinatorTests {

    @MainActor
    @Test func uniqueItemsKeepingLastRetainsLatestDuplicate() {
        let first = ChatItem.systemEvent(id: "dup", message: "first")
        let middle = ChatItem.error(id: "middle", message: "middle")
        let second = ChatItem.systemEvent(id: "dup", message: "second")

        let result = ChatTimelineController.uniqueItemsKeepingLast([first, middle, second])

        #expect(result.orderedIDs == ["middle", "dup"])
        #expect(result.itemByID["dup"] == second)
        #expect(result.itemByID["middle"] == middle)
    }

    @MainActor
    @Test func syntheticWorkLineMapsToAndFromItsSourceChatItemIDs() {
        let controller = ChatTimelineController()
        controller.currentIDs = ["u1", "quiet-work-line:u1", "assistant-1"]
        let workLine = QuietTimelineWorkLine(
            id: "quiet-work-line:u1",
            turnID: "u1",
            sourceItemIDs: ["think-1", "tool-1"],
            buckets: [.init(kind: .tooling, count: 1)],
                        isExpanded: false,
            isLive: false,
            liveStartedAt: nil
        )
        controller.currentWorkLineByID = [workLine.id: workLine]

        #expect(controller.fullTimelineItemID(forRenderedID: workLine.id) == "think-1")
        #expect(controller.renderedID(forFullTimelineItemID: "tool-1") == workLine.id)
        #expect(controller.renderedID(forFullTimelineItemID: workLine.id) == workLine.id)
    }

    @MainActor
    @Test func applyConfigurationWiresBackSwipeCallbackOntoCollectionController() {
        let harness = makeTimelineHarness(sessionId: "session-back")
        let controller = ChatTimelineController()
        let collectionView = UICollectionView(frame: .zero, collectionViewLayout: ChatTimelineController.makeTestLayout())
        var callbackCount = 0
        let config = makeTimelineConfiguration(
            items: [],
            sessionId: "session-back",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer,
            onBackSwipe: { callbackCount += 1 }
        )

        controller.apply(configuration: config, to: collectionView)
        controller.onBackSwipe?()

        #expect(callbackCount == 1)
    }

    @MainActor
    @Test func toolRowsKeepDeferredAttachmentFetchersBeforeAPIClientIsReady() async throws {
        let collectionView = UICollectionView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            collectionViewLayout: ChatTimelineController.makeTestLayout()
        )
        let controller = ChatTimelineController()
        controller.configureDataSource(collectionView: collectionView)

        let reducer = TimelineReducer()
        let toolOutputStore = ToolOutputStore()
        let toolArgsStore = ToolArgsStore()
        let toolSegmentStore = ToolSegmentStore()
        let connection = ServerConnection()
        #expect(connection.apiClient == nil)
        let toolItem = ChatItem.toolCall(
            id: "tool-read-attachment",
            tool: "read",
            argsSummary: "path: /tmp/screenshot.png",
            outputPreview: "Read image file [image/png]",
            outputByteCount: 128,
            isError: false,
            isDone: true
        )

        let config = makeTimelineConfiguration(
            items: [toolItem],
            sessionId: "session-attachment-scope",
            reducer: reducer,
            toolOutputStore: toolOutputStore,
            toolArgsStore: toolArgsStore,
            toolSegmentStore: toolSegmentStore,
            connection: connection,
            scrollController: ChatScrollController(),
            audioPlayer: AudioPlayerService(),
            workspaceId: nil
        )
        controller.apply(configuration: config, to: collectionView)
        collectionView.layoutIfNeeded()

        controller.collectionView(collectionView, didSelectItemAt: IndexPath(item: 0, section: 0))
        collectionView.layoutIfNeeded()

        let cell = try configuredTimelineCell(in: collectionView, item: 0)
        let rowConfig = try #require(cell.contentConfiguration as? ToolTimelineRowConfiguration)
        #expect(rowConfig.sessionMedia.fetchAttachment != nil)
        let sourceProvider = try #require(rowConfig.sessionMedia.makeAttachmentMediaSource)

        #expect(await configureTestConnection(connection, credentials: ServerCredentials(
            host: "127.0.0.1",
            port: 7749,
            token: "test-token",
            name: "Test Server",
            scheme: .https
        )))
        let source = try await sourceProvider("att-image", "image/png", "png")
        #expect(source.url.path == "/sessions/session-attachment-scope/attachments/att-image")
    }

    @MainActor
    @Test func toolRowsUseSessionRawMediaSourceForExternalVideoPaths() async throws {
        let collectionView = UICollectionView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            collectionViewLayout: ChatTimelineController.makeTestLayout()
        )
        let controller = ChatTimelineController()
        controller.configureDataSource(collectionView: collectionView)
        let connection = ServerConnection()
        #expect(connection.apiClient == nil)
        let item = ChatItem.toolCall(
            id: "tool-read-video",
            tool: "read",
            argsSummary: "path: /tmp/movie.mp4",
            outputPreview: "Read video file",
            outputByteCount: 64,
            isError: false,
            isDone: true
        )
        let config = makeTimelineConfiguration(
            items: [item],
            sessionId: "session-video",
            reducer: TimelineReducer(),
            toolOutputStore: ToolOutputStore(),
            toolArgsStore: ToolArgsStore(),
            toolSegmentStore: ToolSegmentStore(),
            connection: connection,
            scrollController: ChatScrollController(),
            audioPlayer: AudioPlayerService(),
            workspaceId: nil
        )
        controller.apply(configuration: config, to: collectionView)
        collectionView.layoutIfNeeded()

        controller.collectionView(collectionView, didSelectItemAt: IndexPath(item: 0, section: 0))
        collectionView.layoutIfNeeded()

        let cell = try configuredTimelineCell(in: collectionView, item: 0)
        let rowConfig = try #require(cell.contentConfiguration as? ToolTimelineRowConfiguration)
        #expect(rowConfig.sessionMedia.fetchSessionFile != nil)
        let provider = try #require(rowConfig.sessionMedia.makeSessionFileMediaSource)

        connection.sessionStore.upsert(makeTestSession(
            id: "session-video",
            workspaceId: "workspace-video"
        ))
        #expect(await configureTestConnection(connection, credentials: ServerCredentials(
            host: "127.0.0.1",
            port: 7749,
            token: "test-token",
            name: "Test Server",
            scheme: .https
        )))
        let source = try await provider("/tmp/movie.mp4")
        let items = URLComponents(url: source.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(source.url.path == "/files/current")
        #expect(Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") }) == [
            "origin": "session", "sessionId": "session-video", "path": "/tmp/movie.mp4",
        ])
    }

    @MainActor
    @Test func toolOutputCompletionDispositionGuardsStaleAndCanceledStates() {
        #expect(
            ChatTimelineController.toolOutputCompletionDisposition(
                output: "ok",
                isTaskCancelled: false,
                activeSessionID: "s1",
                currentSessionID: "s1",
                itemExists: true
            ) == .apply
        )

        #expect(
            ChatTimelineController.toolOutputCompletionDisposition(
                output: "ok",
                isTaskCancelled: true,
                activeSessionID: "s1",
                currentSessionID: "s1",
                itemExists: true
            ) == .canceled
        )

        #expect(
            ChatTimelineController.toolOutputCompletionDisposition(
                output: "ok",
                isTaskCancelled: false,
                activeSessionID: "s1",
                currentSessionID: "s2",
                itemExists: true
            ) == .staleSession
        )

        #expect(
            ChatTimelineController.toolOutputCompletionDisposition(
                output: "ok",
                isTaskCancelled: false,
                activeSessionID: "s1",
                currentSessionID: "s1",
                itemExists: false
            ) == .missingItem
        )

        #expect(
            ChatTimelineController.toolOutputCompletionDisposition(
                output: "",
                isTaskCancelled: false,
                activeSessionID: "s1",
                currentSessionID: "s1",
                itemExists: true
            ) == .emptyOutput
        )
    }

    /// The speaker under a finished reply follows `capabilities.speech` as the chat pushes
    /// it, so a backend that goes away or comes back updates rows already on screen.
    @MainActor
    @Test func assistantSpeakerFollowsReadAloudAvailability() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")
        harness.connection.setAPIClientForTesting(APIClient(
            baseURL: URL(string: "http://test.local:7749")!,
            token: "sk_test"
        ))
        let reply = ChatItem.assistantMessage(id: "assistant-1", text: "Done.", timestamp: Date())
        func apply(readAloud: Bool) throws -> AssistantMessageSpeech? {
            harness.coordinator.apply(
                configuration: makeTimelineConfiguration(
                    items: [reply],
                    sessionId: "session-a",
                    reducer: harness.reducer,
                    toolOutputStore: harness.toolOutputStore,
                    toolArgsStore: harness.toolArgsStore,
                    connection: harness.connection,
                    scrollController: harness.scrollController,
                    audioPlayer: harness.audioPlayer,
                    readAloudAvailable: readAloud
                ),
                to: harness.collectionView
            )
            let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
            return try #require(cell.contentConfiguration as? AssistantTimelineRowConfiguration).speech
        }

        #expect(try apply(readAloud: false) == nil)
        #expect(try apply(readAloud: true) != nil)
        #expect(try apply(readAloud: false) == nil)
    }

    /// A failed read aloud reloads capabilities, which can take the speaker away. The reply
    /// that failed keeps its reason, without the speaker, until it leaves the screen; the
    /// other replies lose the bar.
    @MainActor
    @Test func failedReplyKeepsItsReasonWhenTheSpeakerGoesAway() async throws {
        let harness = makeTimelineHarness(sessionId: "session-a")
        harness.connection.setAPIClientForTesting(APIClient(
            baseURL: URL(string: "http://test.local:7749")!,
            token: "sk_test"
        ))
        let replies: [ChatItem] = [
            .assistantMessage(id: "assistant-1", text: "First.", timestamp: Date()),
            .assistantMessage(id: "assistant-2", text: "Second.", timestamp: Date()),
        ]
        func speech(item: Int) throws -> AssistantMessageSpeech? {
            let cell = try configuredTimelineCell(in: harness.collectionView, item: item)
            return try #require(cell.contentConfiguration as? AssistantTimelineRowConfiguration).speech
        }
        func apply(readAloud: Bool) {
            harness.coordinator.apply(
                configuration: makeTimelineConfiguration(
                    items: replies,
                    sessionId: "session-a",
                    reducer: harness.reducer,
                    toolOutputStore: harness.toolOutputStore,
                    toolArgsStore: harness.toolArgsStore,
                    connection: harness.connection,
                    scrollController: harness.scrollController,
                    audioPlayer: harness.audioPlayer,
                    readAloudAvailable: readAloud
                ),
                to: harness.collectionView
            )
        }

        apply(readAloud: true)
        harness.audioPlayer.toggleSpeech(messageID: "assistant-1") {
            throw APIError.server(status: 503, message: "Read aloud backend is not reachable")
        }
        #expect(await waitForTimelineCondition(timeoutMs: 1_000) {
            await MainActor.run { harness.audioPlayer.playbackFailure != nil }
        })

        // The reload says the backend is gone.
        apply(readAloud: false)
        let failed = try #require(try speech(item: 0))
        #expect(failed.failure != nil)
        #expect(failed.toggle == nil)
        #expect(try speech(item: 1) == nil)

        // It scrolls away; back on screen it has no bar.
        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        harness.coordinator.collectionView(
            harness.collectionView,
            didEndDisplaying: cell,
            forItemAt: IndexPath(item: 0, section: 0)
        )
        harness.coordinator.reconfigureItems(["assistant-1"], in: harness.collectionView)
        #expect(try speech(item: 0) == nil)
    }

    @MainActor
    @Test func assistantMarkdownRowsRenderNatively() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")

        let markdownItem = ChatItem.assistantMessage(
            id: "assistant-md-1",
            text: "# Heading\n\n```swift\nprint(\"hi\")\n```",
            timestamp: Date()
        )

        let config = makeTimelineConfiguration(
            items: [markdownItem],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        // Markdown-bearing assistant messages now render natively via
        // AssistantTimelineRowConfiguration — no SwiftUI fallback needed.
        let nativeConfig = try #require(cell.contentConfiguration as? AssistantTimelineRowConfiguration)
        #expect(nativeConfig.text.contains("# Heading"))
    }

    @MainActor
    @Test func userRowsWithImagesRenderNatively() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")

        let imageItem = ChatItem.userMessage(
            id: "user-image-1",
            text: "",
            images: [ImageAttachment(data: "aGVsbG8=", mimeType: "image/png")],
            timestamp: Date()
        )

        let config = makeTimelineConfiguration(
            items: [imageItem],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        let nativeConfig = try #require(cell.contentConfiguration as? UserTimelineRowConfiguration)
        #expect(nativeConfig.images.count == 1)
    }

    @MainActor
    @Test func systemAndErrorRowsRenderWithNativeConfiguration() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")

        let rows: [ChatItem] = [
            .systemEvent(id: "system-1", message: "Model changed"),
            .error(id: "error-1", message: "Permission denied"),
        ]

        let config = makeTimelineConfiguration(
            items: rows,
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let firstCell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        let secondCell = try configuredTimelineCell(in: harness.collectionView, item: 1)

        #expect(firstCell.contentConfiguration is SystemTimelineRowConfiguration)
        #expect(secondCell.contentConfiguration is ErrorTimelineRowConfiguration)
    }

    @Test func generatedOutputReusesToolRowExpansionLoaderAndFullScreen() async throws {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let id = "card-result"
        var card = TraceEventPresentation(kind: "custom", title: "Arbitrary result", subtitle: nil,
            status: "completed", body: "producer command", fields: nil, accent: "success")
        card.output = .init(kind: "terminal", entryId: "123", command: "producer command", truncated: nil)
        let item = ChatItem.customEvent(id: id, message: "Summary", presentation: card)
        let text = (1...200).map { "saved output line \($0)" }.joined(separator: "\n")
        var fetches = 0
        harness.coordinator._fetchToolOutputForTesting = { sessionId, itemID in
            #expect(sessionId == "session-a")
            #expect(itemID == id)
            fetches += 1
            return .init(text: text)
        }
        harness.coordinator.apply(configuration: makeTimelineConfiguration(items: [item], sessionId: "session-a",
            reducer: harness.reducer, toolOutputStore: harness.toolOutputStore, toolArgsStore: harness.toolArgsStore,
            connection: harness.connection, scrollController: harness.scrollController, audioPlayer: harness.audioPlayer),
            to: harness.collectionView)
        let collapsed = try #require(configuredTimelineCell(in: harness.collectionView, item: 0)
            .contentConfiguration as? CollapsedToolTimelineRowConfiguration)
        #expect(collapsed.chrome.title.contains("Arbitrary result"))
        #expect(!collapsed.chrome.isExpanded)
        #expect(fetches == 0)
        let index = IndexPath(item: 0, section: 0)
        #expect(harness.coordinator.collectionView(harness.collectionView, shouldSelectItemAt: index))
        harness.coordinator.collectionView(harness.collectionView, didSelectItemAt: index)
        #expect(await waitForTimelineCondition(timeoutMs: 1000) {
            await MainActor.run { harness.toolOutputStore.hasCompleteOutput(for: id) }
        })
        let expanded = try #require(harness.coordinator.toolRowConfiguration(itemID: id, item: item) as? ToolTimelineRowConfiguration)
        #expect(expanded.isExpanded)
        guard case .bash(let command, let output, _) = expanded.expandedContent else {
            Issue.record("Expected shared terminal viewport"); return
        }
        #expect(command == "producer command")
        #expect(output == text)
        let reader = ToolTimelineRowFullScreenSupport.staticFullScreenContent(configuration: expanded,
            outputCopyText: nil, terminalTrace: nil)
        guard case .terminal(let fullText, _, _, _) = reader else {
            Issue.record("Expected shared full-screen terminal reader"); return
        }
        #expect(fullText == text)
        #expect(expanded.copyOutputText == text)
        harness.coordinator.collectionView(harness.collectionView, didSelectItemAt: index)
        #expect(!harness.reducer.expandedItemIDs.contains(id))
        harness.coordinator.collectionView(harness.collectionView, didSelectItemAt: index)
        #expect(fetches == 1)
    }

    @Test func presentationOutputDecodesAdditivelyAndUnknownKindDoesNotSelectToolUI() throws {
        let old = try JSONDecoder().decode(TraceEventPresentation.self, from: Data(#"{"kind":"custom","title":"Old card"}"#.utf8))
        #expect(old.output == nil)
        let unknown = try JSONDecoder().decode(TraceEventPresentation.self,
            from: Data(#"{"kind":"custom","title":"Future card","output":{"kind":"future","entryId":"3"}}"#.utf8))
        #expect(unknown.terminalOutput == nil)
        let current = try JSONDecoder().decode(TraceEventPresentation.self,
            from: Data(#"{"kind":"custom","title":"Result","output":{"kind":"terminal","entryId":"3","command":"echo hi","truncated":true}}"#.utf8))
        #expect(current.terminalOutput?.entryId == "3")
        #expect(current.terminalOutput?.truncated == true)
    }

    @MainActor
    @Test func customEventsRenderWithNativeCardConfiguration() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let presentation = TraceEventPresentation(
            kind: "custom",
            title: "Task Notification",
            subtitle: "agent-1",
            status: "completed",
            body: "Background work finished.",
            fields: [TraceEventPresentationField(label: "Result", value: "Readable result")],
            accent: "success"
        )

        let config = makeTimelineConfiguration(
            items: [
                .customEvent(
                    id: "custom-1",
                    message: "Task Notification\nResult: Readable result",
                    presentation: presentation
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
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        let card = try #require(cell.contentConfiguration as? CustomTimelineRowConfiguration)
        #expect(!card.canExpand)
        #expect(!card.isExpanded)
        #expect(card.presentation.fields?.first?.value == "Readable result")
    }

    /// A realized row must follow expansion the reducer changes outside a row tap
    /// (expand-all, a memory-pressure collapse). A large iPad viewport realizes every
    /// row up front, so no later dequeue picks the change up.
    @MainActor
    @Test func reducerDrivenExpansionReconfiguresRealizedRows() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let body = (1...60).map { "output line \($0)" }.joined(separator: "\n")
        let itemID = "custom-log"
        let item = ChatItem.customEvent(
            id: itemID,
            message: "Job completed\n\(body)",
            presentation: TraceEventPresentation(kind: "custom", title: "Job completed", subtitle: nil,
                status: nil, body: body, fields: nil, accent: nil)
        )
        let config = makeTimelineConfiguration(
            items: [item],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)
        let collapsed = try #require(configuredTimelineCell(in: harness.collectionView, item: 0)
            .contentConfiguration as? CustomTimelineRowConfiguration)
        #expect(!collapsed.isExpanded)

        harness.reducer.expandedItemIDs.insert(itemID)
        harness.coordinator.apply(configuration: config, to: harness.collectionView)
        let expanded = try #require(configuredTimelineCell(in: harness.collectionView, item: 0)
            .contentConfiguration as? CustomTimelineRowConfiguration)
        #expect(expanded.isExpanded)

        harness.reducer.expandedItemIDs.remove(itemID)
        harness.coordinator.apply(configuration: config, to: harness.collectionView)
        let collapsedAgain = try #require(configuredTimelineCell(in: harness.collectionView, item: 0)
            .contentConfiguration as? CustomTimelineRowConfiguration)
        #expect(!collapsedAgain.isExpanded)
    }

    @MainActor
    @Test func longCustomEventTogglesBetweenPreviewAndTerminalViewport() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let body = (1...60).map { "output line \($0)" }.joined(separator: "\n")
        let itemID = "custom-log"
        let item = ChatItem.customEvent(
            id: itemID,
            message: "Job completed\n\(body)",
            presentation: TraceEventPresentation(kind: "custom", title: "Job completed", subtitle: nil,
                status: nil, body: body, fields: nil, accent: nil)
        )
        let config = makeTimelineConfiguration(
            items: [item],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let collapsed = try #require(configuredTimelineCell(in: harness.collectionView, item: 0)
            .contentConfiguration as? CustomTimelineRowConfiguration)
        #expect(collapsed.canExpand)
        #expect(!collapsed.isExpanded)
        let collapsedView = CustomTimelineRowContentView(configuration: collapsed)
        let collapsedSize = fittedTimelineSize(for: collapsedView, width: 338)
        #expect(collapsedSize.height < 160)

        harness.coordinator.collectionView(harness.collectionView, didSelectItemAt: IndexPath(item: 0, section: 0))
        #expect(harness.reducer.expandedItemIDs.contains(itemID))
        let expanded = try #require(configuredTimelineCell(in: harness.collectionView, item: 0)
            .contentConfiguration as? CustomTimelineRowConfiguration)
        #expect(expanded.isExpanded)
        let expandedView = CustomTimelineRowContentView(configuration: expanded)
        let expandedSize = fittedTimelineSize(for: expandedView, width: 338)
        #expect(expandedSize.height > collapsedSize.height)
        #expect(expandedSize.height < ToolTimelineRowContentView.maxOutputViewportHeight + 160)
        let terminal = try #require(ChatTimelineController.firstSubview(
            ofType: BashToolRowView.self, in: expandedView
        ))
        #expect(!terminal.isHidden)
        #expect(terminal.outputLabel.text?.contains("output line 60") == true
            || terminal.outputLabel.attributedText?.string.contains("output line 60") == true)

        harness.coordinator.collectionView(harness.collectionView, didSelectItemAt: IndexPath(item: 0, section: 0))
        #expect(!harness.reducer.expandedItemIDs.contains(itemID))
    }

    /// A job's result in the chat style is one line of the event's own title, status,
    /// and accent; its tap opens the output row Full draws. Full keeps its tool chrome.
    @MainActor
    @Test func chatStyleDrawsATerminalEventAsOneLineThatOpensItsOutput() throws {
        let itemID = "custom-job"
        let item = ChatItem.customEvent(
            id: itemID,
            message: "Background job bash-82",
            presentation: TraceEventPresentation(
                kind: "custom", title: "Background job bash-82", subtitle: nil, status: "Failed",
                body: "npm test", fields: [TraceEventPresentationField(label: "Result", value: "Exit 65")],
                accent: "error",
                output: .init(kind: "terminal", entryId: itemID, command: "npm test", truncated: false)
            )
        )
        func firstRow(_ harness: TimelineTestHarness, _ style: ChatTimelineChromeStyle) throws -> UIContentConfiguration? {
            harness.coordinator.apply(configuration: makeTimelineConfiguration(
                items: [item], sessionId: "session-a", reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore, toolArgsStore: harness.toolArgsStore,
                connection: harness.connection, scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer, chromeStyle: style
            ), to: harness.collectionView)
            return try configuredTimelineCell(in: harness.collectionView, item: 0).contentConfiguration
        }

        let chat = makeTimelineHarness(sessionId: "session-a")
        let chatRow = try firstRow(chat, .conversation)
        let line = try #require(chatRow as? QuietCardTimelineRowConfiguration)
        #expect(line.title == "Background job bash-82")
        #expect(line.status == "failed")
        #expect(line.accent == "error")
        let lineView = QuietCardTimelineRowContentView(configuration: line)
        #expect(fittedTimelineSize(for: lineView, width: 358).height >= 44)
        lineView.frame = CGRect(x: 0, y: 0, width: 358, height: 44)
        lineView.layoutIfNeeded()
        let title = try #require(ChatTimelineController.firstSubview(ofType: ChatFoldLineView.self, in: lineView)?.titleLabel)
        #expect(title.frame.width >= title.intrinsicContentSize.width - 0.5, "the title is cut on a row it fits: \(title.frame)")
        let button = try #require(ChatTimelineController.firstSubview(ofType: ChatFoldLineButton.self, in: lineView))
        #expect(button.accessibilityLabel == "Background job bash-82, failed")
        #expect(button.accessibilityTraits.contains(.button))

        let openLine = try #require(line.onOpen)
        openLine()
        #expect(chat.reducer.expandedItemIDs.contains(itemID))
        let openCell = try configuredTimelineCell(in: chat.collectionView, item: 0)
        let open = try #require(openCell.contentConfiguration as? ToolTimelineRowConfiguration)
        #expect(open.isExpanded)

        let full = makeTimelineHarness(sessionId: "session-a")
        let fullRow = try firstRow(full, .standard)
        #expect(fullRow is CollapsedToolTimelineRowConfiguration)
    }

    /// An answered ask's recap in the chat style folds to its questions and answers,
    /// and its tap opens the full option list as the bubble's text. Full draws the full
    /// list with no fold.
    @MainActor
    @Test func chatStyleFoldsAnAnsweredAskToItsAnswers() throws {
        let details: JSONValue = .object([
            "questions": .array([.object([
                "id": .string("scope"), "question": .string("Which scope?"),
                "options": .array([
                    .object(["value": .string("minimal"), "label": .string("Minimal patch")]),
                    .object(["value": .string("full"), "label": .string("Full refactor")]),
                ]),
            ])]),
            "answers": .object(["scope": .string("minimal")]),
            "allIgnored": .bool(false),
        ])
        let itemID = TimelineReducer.askAnswerItemID(toolCallID: "ask-1")
        // As history delivers it: the call and its result; the reducer adds the recap row.
        let interaction = ToolOutputPresentation(kind: "interactive")
        let timestamp = "2026-10-01T00:00:00.000Z"
        let history: [TraceEvent] = [
            .init(id: "ask-1", type: .toolCall, timestamp: timestamp, tool: "ask",
                  args: ["questions": .array([.object(["id": "scope", "question": "Which scope?"])])],
                  outputPresentation: interaction),
            .init(id: "result-1", type: .toolResult, timestamp: timestamp, toolCallId: "ask-1",
                  details: details, outputPresentation: interaction),
        ]
        func firstRow(_ harness: TimelineTestHarness, _ style: ChatTimelineChromeStyle) throws -> UserTimelineRowConfiguration {
            if harness.reducer.items.isEmpty { harness.reducer.loadSession(history) }
            let item = try #require(harness.reducer.items.first { $0.id == itemID })
            harness.coordinator.apply(configuration: makeTimelineConfiguration(
                items: [item], sessionId: "session-a", reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore, toolArgsStore: harness.toolArgsStore,
                connection: harness.connection, scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer, chromeStyle: style
            ), to: harness.collectionView)
            let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
            return try #require(cell.contentConfiguration as? UserTimelineRowConfiguration)
        }

        let chat = makeTimelineHarness(sessionId: "session-a")
        let foldedRow = try firstRow(chat, .conversation)
        let folded = try #require(foldedRow.askRecap)
        #expect(folded.pairs == [AskAnswerPair(question: "Which scope?", answer: "Minimal patch")])
        #expect(!folded.isExpanded)
        #expect(folded.footerTitle == "1 answer \u{00B7} show question")

        chat.coordinator.collectionView(chat.collectionView, didSelectItemAt: IndexPath(item: 0, section: 0))
        let openRow = try firstRow(chat, .conversation)
        let open = try #require(openRow.askRecap)
        #expect(open.isExpanded)
        let toggle = try #require(open.onToggle)
        toggle()
        #expect(!chat.reducer.expandedItemIDs.contains(itemID))

        // A reload can draw the row before its call's result is back in the store; the
        // row's item never changes, yet it folds once the result is there.
        let reloaded = makeTimelineHarness(sessionId: "session-a")
        reloaded.reducer.loadSession(history)
        reloaded.reducer.toolDetailsStore.remove(for: "ask-1")
        let drawnEarly = try firstRow(reloaded, .conversation)
        #expect(drawnEarly.askRecap == nil)
        reloaded.reducer.toolDetailsStore.set(details, for: "ask-1")
        let redrawn = try firstRow(reloaded, .conversation)
        #expect(redrawn.askRecap?.isExpanded == false)

        let full = makeTimelineHarness(sessionId: "session-a")
        let fullRow = try firstRow(full, .standard)
        #expect(fullRow.askRecap == nil)
        #expect(fullRow.text.contains("○ Full refactor"))
    }

    /// Open in the chat style, a card with a long body shows all of it as wrapped text
    /// under a collapse chevron, never clipped in a terminal viewport; Full keeps the
    /// viewport for an expanded body.
    @MainActor
    @Test func chatStyleOpenCardShowsItsWholeBodyUnderACollapseChevron() throws {
        let body = (1...30).map { "hand-off line \($0)" }.joined(separator: "\n")
        func view(foldsToLine: Bool) -> CustomTimelineRowContentView {
            var configuration = CustomTimelineRowConfiguration(
                message: "Fresh start",
                presentation: TraceEventPresentation(
                    kind: "custom", title: "Fresh start", subtitle: nil, status: "hand-off",
                    body: body, fields: nil, accent: "info"
                ),
                isExpanded: true,
                bodyWidth: 320
            )
            configuration.foldsToLine = foldsToLine
            let view = CustomTimelineRowContentView(configuration: configuration)
            view.frame = CGRect(x: 0, y: 0, width: 360, height: 1_000)
            view.layoutIfNeeded()
            return view
        }
        func part<T>(_ view: CustomTimelineRowContentView, _ name: String) throws -> T {
            try #require(Mirror(reflecting: view).children.first { $0.label == name }?.value as? T)
        }

        let chat = view(foldsToLine: true)
        let label: UILabel = try part(chat, "bodyLabel")
        #expect(!label.isHidden && label.numberOfLines == 0 && label.text == body)
        let chevron: UIImageView = try part(chat, "foldChevronView")
        #expect(!chevron.isHidden && chevron.image != nil)
        let terminal: BashToolRowView = try part(chat, "bashBodyView")
        #expect(terminal.isHidden)

        let full = view(foldsToLine: false)
        let fullTerminal: BashToolRowView = try part(full, "bashBodyView")
        let fullChevron: UIImageView = try part(full, "foldChevronView")
        #expect(!fullTerminal.isHidden && fullChevron.isHidden)
    }

    /// A card opens from its line to the card Full draws, and that card's tap closes
    /// it back to the line even when its body has nothing more to expand. A card with
    /// nothing past its title is a line that opens nothing.
    @MainActor
    @Test func chatStyleCardOpensFromItsLineAndClosesBackToIt() throws {
        func card(_ id: String, fields: [TraceEventPresentationField]?) -> ChatItem {
            .customEvent(id: id, message: "Deploy", presentation: TraceEventPresentation(
                kind: "custom", title: "Deploy", subtitle: nil, status: "done", body: nil,
                fields: fields, accent: "success"
            ))
        }
        let harness = makeTimelineHarness(sessionId: "session-a")
        let items = [card("card-fields", fields: [.init(label: "Host", value: "mac")]), card("card-bare", fields: nil)]
        func cell(_ index: Int) throws -> UIContentConfiguration? {
            harness.coordinator.apply(configuration: makeTimelineConfiguration(
                items: items, sessionId: "session-a", reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore, toolArgsStore: harness.toolArgsStore,
                connection: harness.connection, scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer, chromeStyle: .conversation
            ), to: harness.collectionView)
            return try configuredTimelineCell(in: harness.collectionView, item: index).contentConfiguration
        }

        let bare = try #require(try cell(1) as? QuietCardTimelineRowConfiguration)
        #expect(bare.onOpen == nil)
        let line = try #require(try cell(0) as? QuietCardTimelineRowConfiguration)
        let openLine = try #require(line.onOpen)
        openLine()
        let open = try #require(try cell(0) as? CustomTimelineRowConfiguration)
        #expect(!open.canExpand)
        #expect(open.canToggle)
        let close = try #require(open.onToggleExpand)
        close()
        #expect(!harness.reducer.expandedItemIDs.contains("card-fields"))
        let closed = try cell(0)
        #expect(closed is QuietCardTimelineRowConfiguration)
    }

    /// A child's report in the chat style is one line of its sender, how its run ended,
    /// and its first line; a tap opens the whole card in place, whose tap folds it back.
    /// Full draws the card.
    @MainActor
    @Test func chatStyleFoldsAReportToOneLineThatOpensInPlace() throws {
        let origin = MessageOrigin(
            kind: "session", sessionId: "child", name: "netaccess-lead", intent: "report", outcome: "done"
        )
        let items: [ChatItem] = [
            .agentMessage(id: "report", text: "**B4** nits fixed, re-reviewed.\n\nAll green.", origin: origin, timestamp: Date()),
            .agentMessage(
                id: "task",
                text: "Fix the B4 nits.",
                origin: MessageOrigin(kind: "session", sessionId: "lead", name: "Lead", intent: "task"),
                timestamp: Date()
            ),
        ]
        func row(_ harness: TimelineTestHarness, _ style: ChatTimelineChromeStyle, _ index: Int = 0) throws -> UIContentConfiguration? {
            harness.coordinator.apply(configuration: makeTimelineConfiguration(
                items: items, sessionId: "session-a", reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore, toolArgsStore: harness.toolArgsStore,
                connection: harness.connection, scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer, chromeStyle: style
            ), to: harness.collectionView)
            return try configuredTimelineCell(in: harness.collectionView, item: index).contentConfiguration
        }

        let chat = makeTimelineHarness(sessionId: "session-a")
        let line = try #require(try row(chat, .conversation) as? QuietCardTimelineRowConfiguration)
        #expect(line.title == "netaccess-lead")
        #expect(line.status == "Done \u{00B7} B4 nits fixed, re-reviewed.")
        #expect(line.accent == "success")
        // Without an outcome the line is the sender and the first line.
        let task = try #require(try row(chat, .conversation, 1) as? QuietCardTimelineRowConfiguration)
        #expect(task.status == "Fix the B4 nits." && task.accent == nil)

        // The sender stays whole and the long status gives way on a narrow row.
        let lineView = QuietCardTimelineRowContentView(configuration: line)
        lineView.frame = CGRect(x: 0, y: 0, width: 240, height: 44)
        lineView.layoutIfNeeded()
        let title = try #require(ChatTimelineController.firstSubview(ofType: ChatFoldLineView.self, in: lineView)?.titleLabel)
        #expect(title.frame.width >= title.intrinsicContentSize.width - 0.5, "the sender is cut: \(title.frame)")

        let open = try #require(line.onOpen)
        open()
        #expect(chat.reducer.expandedItemIDs.contains("report"))
        let card = try #require(try row(chat, .conversation) as? UserTimelineRowConfiguration)
        let message = try #require(card.agentMessage)
        #expect(message.isExpanded && message.canExpand && message.showsWholeMessage)
        // The open card keeps the outcome its line showed.
        #expect(message.origin.intentSubtitle == "Report \u{00B7} Done")
        let fold = try #require(message.onToggleExpand)
        fold()
        #expect(!chat.reducer.expandedItemIDs.contains("report"))
        #expect(try row(chat, .conversation) is QuietCardTimelineRowConfiguration)

        let full = makeTimelineHarness(sessionId: "session-a")
        let fullRow = try #require(try row(full, .standard) as? UserTimelineRowConfiguration)
        #expect(fullRow.agentMessage?.isExpanded == false)
    }

    /// A message stamped with a `view` origin draws as an agent message from the view (never as
    /// the person's own bubble), with no sender link to another session.
    @MainActor
    @Test func viewOriginDrawsAsAgentMessageWithoutSenderLink() throws {
        let origin = MessageOrigin(
            kind: "view", sessionId: "session-a", name: "Work", intent: "message", view: "acme.work"
        )
        let items: [ChatItem] = [
            .agentMessage(id: "view-msg", text: "Looks good: w12/a3", origin: origin, timestamp: Date()),
        ]
        func row(_ harness: TimelineTestHarness, _ style: ChatTimelineChromeStyle) throws -> UIContentConfiguration? {
            harness.coordinator.apply(configuration: makeTimelineConfiguration(
                items: items, sessionId: "session-a", reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore, toolArgsStore: harness.toolArgsStore,
                connection: harness.connection, scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer, chromeStyle: style
            ), to: harness.collectionView)
            return try configuredTimelineCell(in: harness.collectionView, item: 0).contentConfiguration
        }

        let full = makeTimelineHarness(sessionId: "session-a")
        let fullRow = try #require(try row(full, .standard) as? UserTimelineRowConfiguration)
        let fullCard = try #require(fullRow.agentMessage)
        #expect(fullCard.origin == origin)
        #expect(fullCard.origin.senderName == "Work")
        #expect(fullCard.onOpenSender == nil)
        #expect(fullCard.sender == nil)

        let chat = makeTimelineHarness(sessionId: "session-a")
        let line = try #require(try row(chat, .conversation) as? QuietCardTimelineRowConfiguration)
        #expect(line.title == "Work")
        #expect(line.status == "Looks good: w12/a3")
        let open = try #require(line.onOpen)
        open()
        let opened = try #require(try row(chat, .conversation) as? UserTimelineRowConfiguration)
        let openedCard = try #require(opened.agentMessage)
        #expect(openedCard.origin.isView)
        #expect(openedCard.onOpenSender == nil)
    }

    /// A finished compaction in the chat style is one line, with no size: a count before
    /// alone would read as the context's size now. A tap opens the compaction row Full
    /// draws, whose toggle closes it back.
    @MainActor
    @Test func chatStyleFoldsACompactionToOneLine() throws {
        let summary = (1...6).map { "Summary line \($0)" }.joined(separator: "\n")
        let items: [ChatItem] = [.systemEvent(id: "compaction", message: "Context compacted (182,400 tokens): \(summary)")]
        func row(_ harness: TimelineTestHarness, _ style: ChatTimelineChromeStyle) throws -> UIContentConfiguration? {
            harness.coordinator.apply(configuration: makeTimelineConfiguration(
                items: items, sessionId: "session-a", reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore, toolArgsStore: harness.toolArgsStore,
                connection: harness.connection, scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer, chromeStyle: style
            ), to: harness.collectionView)
            return try configuredTimelineCell(in: harness.collectionView, item: 0).contentConfiguration
        }

        let chat = makeTimelineHarness(sessionId: "session-a")
        let line = try #require(try row(chat, .conversation) as? QuietCardTimelineRowConfiguration)
        #expect(line.title == "Context compacted" && line.status == nil)
        let open = try #require(line.onOpen)
        open()
        let opened = try #require(try row(chat, .conversation) as? CompactionTimelineRowConfiguration)
        #expect(opened.isExpanded)
        let close = try #require(opened.onToggleExpand)
        close()
        #expect(try row(chat, .conversation) is QuietCardTimelineRowConfiguration)

        let full = makeTimelineHarness(sessionId: "session-a")
        let fullRow = try #require(try row(full, .standard) as? CompactionTimelineRowConfiguration)
        #expect(!fullRow.isExpanded)
    }

    @MainActor
    @Test func expandedCustomEventOpensTerminalReader() throws {
        let body = (1...40).map { "build output line \($0)" }.joined(separator: "\n")
        var opened: FullScreenCodeContent?
        let configuration = CustomTimelineRowConfiguration(
            message: "Job completed\n\(body)",
            presentation: TraceEventPresentation(
                kind: "custom",
                title: "Job completed",
                subtitle: nil,
                status: nil,
                body: body,
                fields: nil,
                accent: nil
            ),
            isExpanded: true,
            bodyWidth: 338,
            openFullScreen: { payload in
                if case .document(let content, _) = payload.kind {
                    opened = content
                }
            }
        )
        let view = CustomTimelineRowContentView(configuration: configuration)
        view.bounds = CGRect(x: 0, y: 0, width: 338, height: 400)
        view.layoutIfNeeded()
        let button = try #require(
            ChatTimelineController.firstSubview(ofType: UIButton.self, in: view)
        )
        #expect(button.accessibilityIdentifier == "custom.terminal")
        button.sendActions(for: .touchUpInside)
        guard case .terminal(let content, _, _, _)? = opened else {
            Issue.record("expected terminal reader, got \(String(describing: opened))")
            return
        }
        #expect(content.contains("build output line 40"))
    }

    @MainActor
    @Test func shortAndFieldsOnlyCustomEventsDoNotExpand() {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let rows: [ChatItem] = [
            .customEvent(id: "short", message: "Done\nOK", presentation:
                TraceEventPresentation(kind: "custom", title: "Done", subtitle: nil,
                    status: nil, body: "OK", fields: nil, accent: nil)),
            .customEvent(id: "fields", message: "Done", presentation:
                TraceEventPresentation(kind: "custom", title: "Done", subtitle: nil,
                    status: nil, body: nil, fields: [
                        TraceEventPresentationField(label: "Result", value: "OK")
                    ], accent: nil)),
        ]
        let config = makeTimelineConfiguration(
            items: rows,
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)
        for (index, row) in rows.enumerated() {
            let card = harness.coordinator.systemEventRowConfiguration(itemID: row.id, item: row)
                as? CustomTimelineRowConfiguration
            #expect(card?.canExpand == false)
            harness.coordinator.collectionView(harness.collectionView,
                didSelectItemAt: IndexPath(item: index, section: 0))
            #expect(!harness.reducer.expandedItemIDs.contains(row.id))
        }
    }

    @MainActor
    @Test func compactionRowsRenderWithNativeConfiguration() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let router = ReviewCommentSelectionRouter { _ in }

        let rows: [ChatItem] = [
            .systemEvent(
                id: "compaction-1",
                message: "Context compacted (12,345 tokens): ## Goal\n1. Keep calm"
            ),
        ]

        let config = makeTimelineConfiguration(
            items: rows,
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer,
            reviewCommentSelectionRouter: router
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        let compactionConfig = try #require(cell.contentConfiguration as? CompactionTimelineRowConfiguration)
        #expect(compactionConfig.presentation.phase == .completed)
        #expect(compactionConfig.presentation.tokensBefore == 12_345)
        #expect(compactionConfig.canExpand)
        #expect(compactionConfig.itemID == "compaction-1")
        #expect(compactionConfig.interactionContext === harness.coordinator.interactionContext)
    }

    @MainActor
    @Test func thinkingRowsAutoRenderExpandedWithNativeConfiguration() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")

        let rows: [ChatItem] = [
            .thinking(id: "thinking-1", preview: "full reasoning block", hasMore: false, isDone: true),
        ]

        let config = makeTimelineConfiguration(
            items: rows,
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        let thinkingConfig = try #require(cell.contentConfiguration as? ThinkingTimelineRowConfiguration)
        #expect(thinkingConfig.isDone)
        #expect(thinkingConfig.previewText == "full reasoning block")
    }

    @MainActor
    @Test func audioClipRowsRenderWithNativeConfiguration() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")

        let rows: [ChatItem] = [
            .audioClip(
                id: "audio-1",
                title: "Harness Clip",
                fileURL: URL(fileURLWithPath: "/tmp/harness-audio.wav"),
                timestamp: Date()
            ),
        ]

        let config = makeTimelineConfiguration(
            items: rows,
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        #expect(cell.contentConfiguration is AudioClipTimelineRowConfiguration)
    }

    @MainActor
    @Test func loadMoreAndWorkingRowsRenderWithNativeConfiguration() throws {
        var showEarlierTapped = 0

        do {
            let harness = makeTimelineHarness(sessionId: "session-a")
            let withHiddenRows = makeTimelineConfiguration(
                items: [.systemEvent(id: "system-1", message: "Context compacted")],
                hiddenCount: 4,
                renderWindowStep: 2,
                onShowEarlier: { showEarlierTapped += 1 },
                sessionId: "session-a",
                reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore,
                toolArgsStore: harness.toolArgsStore,
                connection: harness.connection,
                scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer
            )
            harness.coordinator.apply(configuration: withHiddenRows, to: harness.collectionView)

            let loadMoreCell = try configuredTimelineCell(in: harness.collectionView, item: 0)
            #expect(loadMoreCell.contentConfiguration is LoadMoreTimelineRowConfiguration)

            // sanity check closure is wired in config payload
            if let config = loadMoreCell.contentConfiguration as? LoadMoreTimelineRowConfiguration {
                config.onRequestEarlier()
            }
            #expect(showEarlierTapped == 1)
        }

        do {
            let harness = makeTimelineHarness(sessionId: "session-a")
            let busy = makeTimelineConfiguration(
                items: [],
                isBusy: true,
                streamingAssistantID: nil,
                sessionId: "session-a",
                reducer: harness.reducer,
                toolOutputStore: harness.toolOutputStore,
                toolArgsStore: harness.toolArgsStore,
                connection: harness.connection,
                scrollController: harness.scrollController,
                audioPlayer: harness.audioPlayer
            )
            harness.coordinator.apply(configuration: busy, to: harness.collectionView)

            let workingCell = try configuredTimelineCell(in: harness.collectionView, item: 0)
            #expect(workingCell.contentConfiguration is WorkingIndicatorTimelineRowConfiguration)
        }
    }

    @MainActor
    @Test func loadMoreRowSelectionIsNotASecondActionOwner() throws {
        var callbackCount = 0
        let harness = makeTimelineHarness(sessionId: "session-load-more-selection")
        let config = makeTimelineConfiguration(
            items: [.systemEvent(id: "system-1", message: "Context compacted")],
            hiddenCount: 196,
            renderWindowStep: 60,
            onShowEarlier: { callbackCount += 1 },
            sessionId: "session-load-more-selection",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)
        harness.collectionView.layoutIfNeeded()
        _ = try configuredTimelineCell(in: harness.collectionView, item: 0)

        let indexPath = IndexPath(item: 0, section: 0)
        #expect(
            harness.coordinator.collectionView(
                harness.collectionView,
                shouldSelectItemAt: indexPath
            ) == false
        )

        // Force a selected state the production shouldSelect path would refuse,
        // then prove didSelect is a no-op that clears sticky selection.
        harness.collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
        #expect(harness.collectionView.indexPathsForSelectedItems == [indexPath])

        harness.coordinator.collectionView(
            harness.collectionView,
            didSelectItemAt: indexPath
        )
        #expect(callbackCount == 0)
        #expect(harness.collectionView.indexPathsForSelectedItems?.isEmpty ?? true)
    }

    @MainActor
    @Test func quietWorkLineSelectionIsNotASecondActionOwner() throws {
        var callbackCount = 0
        let workLine = QuietTimelineWorkLine(
            id: "quiet-work-line:turn-1",
            turnID: "turn-1",
            sourceItemIDs: ["thinking-1", "tool-1"],
            buckets: [.init(kind: .tooling, count: 1)],
                        isExpanded: false,
            isLive: false,
            liveStartedAt: nil
        )
        let harness = makeTimelineHarness(sessionId: "session-quiet-work-selection")
        let config = makeTimelineConfiguration(
            items: [],
            fullTimelineItemIDs: nil,
            displayRows: [.quietWork(workLine)],
            workLineByID: [workLine.id: workLine],
            hiddenCount: 0,
            renderWindowStep: 50,
            isBusy: false,
            streamingAssistantID: nil,
            onShowEarlier: {},
            scrollCommand: nil,
            sessionId: "session-quiet-work-selection",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            toolSegmentStore: harness.toolSegmentStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer,
            onBackSwipe: {},
            onQuietWorkLineToggle: { _ in callbackCount += 1 },
            topOverlap: 0,
            bottomOverlap: 0,
            reviewCommentSelectionRouter: nil,
            workspaceId: "ws-test"
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)
        harness.collectionView.layoutIfNeeded()

        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        let row = try #require(
            timelineFirstView(ofType: QuietWorkLineTimelineRowContentView.self, in: cell.contentView)
        )
        let button = try #require(timelineFirstView(ofType: UIButton.self, in: row))
        #expect(
            cell.bounds.height >= 44,
            "quiet work row self-sized to \(cell.bounds.height)pt, below the 44pt minimum touch target"
        )

        let indexPath = IndexPath(item: 0, section: 0)
        #expect(
            harness.coordinator.collectionView(
                harness.collectionView,
                shouldSelectItemAt: indexPath
            ) == false
        )

        // Force a selected state the production shouldSelect path would refuse,
        // then prove didSelect is a no-op that clears sticky selection.
        harness.collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
        #expect(harness.collectionView.indexPathsForSelectedItems == [indexPath])

        harness.coordinator.collectionView(
            harness.collectionView,
            didSelectItemAt: indexPath
        )
        #expect(callbackCount == 0)
        #expect(harness.collectionView.indexPathsForSelectedItems?.isEmpty ?? true)

        // The button remains the sole action owner.
        button.sendActions(for: .touchUpInside)
        #expect(callbackCount == 1)
    }

    @MainActor
    @Test func timelineKeyboardDismissGestureYieldsToControls() {
        let button = UIButton(type: .system)
        let textField = UITextField()
        let label = UILabel()
        let video = NativeMarkdownVideoView()
        let playerChrome = UIView()
        video.addSubview(playerChrome)

        #expect(!ChatTimelineController.shouldReceiveTimelineGestureTouch(from: button))
        #expect(!ChatTimelineController.shouldReceiveTimelineGestureTouch(from: textField))
        #expect(ChatTimelineController.shouldReceiveTimelineGestureTouch(from: label))
        #expect(!ChatTimelineController.shouldReceiveTimelineGestureTouch(from: video))
        #expect(!ChatTimelineController.shouldReceiveTimelineGestureTouch(from: playerChrome))
    }

    @MainActor
    @Test func tappingToolRowTogglesExpansionEvenWithoutMaterializedCell() {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let toolID = "tool-read-1"

        harness.toolArgsStore.set(["path": .string("src/main.swift")], for: toolID)
        let config = makeTimelineConfiguration(
            items: [
                .toolCall(
                    id: toolID,
                    tool: "read",
                    argsSummary: "path: src/main.swift",
                    outputPreview: "line1\nline2",
                    outputByteCount: 16,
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
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        // Intentionally do not materialize the cell via `configuredTimelineCell(...)`.
        // Selection handling should still toggle expansion state based on item ID.
        harness.coordinator.collectionView(
            harness.collectionView,
            didSelectItemAt: IndexPath(item: 0, section: 0)
        )

        #expect(harness.reducer.expandedItemIDs.contains(toolID))
    }

    @MainActor
    @Test func tappingReadImageToolExpandsWhenCollapsedPreviewUnavailable() throws {
        let harness = makeTimelineHarness(sessionId: "session-read-image")
        let toolID = "tool-read-image-1"
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="

        harness.toolArgsStore.set(["path": .string("fixtures/icon.png")], for: toolID)
        harness.toolOutputStore.append("Read image file [image/png]\n\ndata:image/png;base64,\(pngBase64)", to: toolID)

        harness.applyAndLayout(
            items: [
                .toolCall(
                    id: toolID,
                    tool: "read",
                    argsSummary: "path: fixtures/icon.png",
                    outputPreview: "data:image/png;base64,\(pngBase64)",
                    outputByteCount: pngBase64.utf8.count,
                    isError: false,
                    isDone: true
                ),
            ],
            isBusy: false
        )

        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        let config = try #require(timelineToolRowConfiguration(from: cell.contentConfiguration))
        #expect(config.collapsedImageBase64 == nil)

        harness.coordinator.collectionView(
            harness.collectionView,
            didSelectItemAt: IndexPath(item: 0, section: 0)
        )

        #expect(harness.reducer.expandedItemIDs.contains(toolID))
    }

    @MainActor
    @Test func compactionChevronActionTogglesExpansionWhenSummaryIsLong() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let itemID = "compaction-expand-1"
        let summary = String(repeating: "keep-calm ", count: 24)

        let config = makeTimelineConfiguration(
            items: [
                .systemEvent(id: itemID, message: "Context compacted: \(summary)"),
            ],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )

        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        let compactionConfig = try #require(cell.contentConfiguration as? CompactionTimelineRowConfiguration)
        let toggle = try #require(compactionConfig.onToggleExpand)

        toggle()
        #expect(harness.reducer.expandedItemIDs.contains(itemID))

        toggle()
        #expect(!harness.reducer.expandedItemIDs.contains(itemID))
    }

    @MainActor
    @Test func branchContextRendersAsExpandableSummaryRow() throws {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let itemID = "branch-summary-1"
        let summary = String(repeating: "preserve tree QA notes ", count: 12)

        let config = makeTimelineConfiguration(
            items: [
                .systemEvent(id: itemID, message: "Branch context: ## Goal\n\(summary)"),
            ],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )

        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let cell = try configuredTimelineCell(in: harness.collectionView, item: 0)
        let branchConfig = try #require(cell.contentConfiguration as? CompactionTimelineRowConfiguration)
        #expect(branchConfig.presentation.phase == .branchSummary)
        #expect(branchConfig.presentation.detail?.hasPrefix("## Goal") == true)
        #expect(branchConfig.canExpand)
        #expect(branchConfig.onToggleExpand != nil)
    }

    @MainActor
    @Test func tappingCompactionRowDoesNotToggleExpansion() {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let itemID = "compaction-expand-1"
        let summary = String(repeating: "keep-calm ", count: 24)

        let config = makeTimelineConfiguration(
            items: [
                .systemEvent(id: itemID, message: "Context compacted: \(summary)"),
            ],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )

        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        harness.coordinator.collectionView(
            harness.collectionView,
            didSelectItemAt: IndexPath(item: 0, section: 0)
        )

        #expect(!harness.reducer.expandedItemIDs.contains(itemID))
    }

    @MainActor
    @Test func compactionRowContentViewReportsFiniteFittingSize() {
        let config = CompactionTimelineRowConfiguration(
            presentation: .init(
                phase: .completed,
                detail: "## Goal\n1. Continue migration\n2. Keep animations subtle",
                tokensBefore: 98_765
            ),
            isExpanded: false
        )

        let view = CompactionTimelineRowContentView(configuration: config)
        let fitting = fittedTimelineSize(for: view, width: 338)

        #expect(fitting.width.isFinite)
        #expect(fitting.height.isFinite)
        #expect(fitting.height < 10_000)
    }

    @MainActor
    @Test func compactionRowCollapsedDetailUsesSingleLinePreview() throws {
        let config = CompactionTimelineRowConfiguration(
            presentation: .init(
                phase: .completed,
                detail: "## Goal\n1. Continue migration\n2. Keep animations subtle",
                tokensBefore: 98_765
            ),
            isExpanded: false
        )

        let view = CompactionTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 338)

        let detailLabel = try #require(timelineAllLabels(in: view).first {
            timelineRenderedText(of: $0).contains("Goal") || timelineRenderedText(of: $0).contains("Continue migration")
        })

        #expect(detailLabel.numberOfLines == 1)
    }

    @MainActor
    @Test func compactionRowExpandedUsesMarkdownRenderer() throws {
        let config = CompactionTimelineRowConfiguration(
            presentation: .init(
                phase: .completed,
                detail: "## Goal\n1. Continue migration\n2. Keep animations subtle",
                tokensBefore: 98_765
            ),
            isExpanded: true
        )

        let view = CompactionTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 338)

        let markdownView = try #require(timelineFirstView(ofType: AssistantMarkdownContentView.self, in: view))
        #expect(!markdownView.isHidden)

        let rendered = timelineAllTextViews(in: markdownView)
            .map { $0.attributedText?.string ?? $0.text ?? "" }
            .joined(separator: "\n")
        #expect(rendered.contains("Goal"))
    }

    @MainActor
    @Test func compactionRowExpandedSelectedTextEditMenuPrependsCommentAction() throws {
        let interactionCtx = TimelineInteractionContext()
        interactionCtx.reviewCommentSelectionRouter = ReviewCommentSelectionRouter { _ in }
        interactionCtx.sessionId = "session-1"

        let config = CompactionTimelineRowConfiguration(
            presentation: .init(
                phase: .completed,
                detail: "## Goal\nAlpha beta gamma",
                tokensBefore: 98_765
            ),
            isExpanded: true,
            interactionContext: interactionCtx,
            itemID: "compaction-1"
        )

        let view = CompactionTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 338)

        let markdownView = try #require(timelineFirstView(ofType: AssistantMarkdownContentView.self, in: view))
        let textView = try #require(timelineFirstTextView(in: markdownView))
        let menu = try #require(markdownView.textLinkDelegate.textView(
            textView,
            editMenuForTextIn: NSRange(location: 0, length: 5),
            suggestedActions: [UIAction(title: "Copy") { _ in }]
        ))

        #expect(timelineActionTitles(in: menu) == ["Comment", "Copy"])
    }

    @MainActor
    @Test func compactionRowCollapseAfterExpandShrinksHeight() {
        let detail = String(repeating: "reasoning line\n", count: 100)

        // Expand first: markdown view renders fully.
        let expandedConfig = CompactionTimelineRowConfiguration(
            presentation: .init(phase: .completed, detail: detail, tokensBefore: 42_000),
            isExpanded: true
        )
        let view = CompactionTimelineRowContentView(configuration: expandedConfig)
        let expandedSize = fittedTimelineSize(for: view, width: 338)

        // Collapse: reconfigure with isExpanded = false.
        let collapsedConfig = CompactionTimelineRowConfiguration(
            presentation: .init(phase: .completed, detail: detail, tokensBefore: 42_000),
            isExpanded: false
        )
        view.configuration = collapsedConfig
        let collapsedSize = fittedTimelineSize(for: view, width: 338)

        // Collapsed must be substantially shorter than expanded (header + 1-line detail).
        // Expanded 100 lines of text should be > 500pt. Collapsed should be < 80pt.
        #expect(expandedSize.height > 200, "expanded should be tall, got \(expandedSize.height)")
        #expect(collapsedSize.height < 80, "collapsed should shrink, got \(collapsedSize.height)")
    }

    @MainActor
    @Test func assistantRowContentViewReportsFiniteFittingSizeForMarkdown() {
        let markdown = """
        # Opus Session

        | Key | Value |
        | --- | ----- |
        | mode | opus |
        | state | active |

        ```swift
        for i in 0..<200 {
            print("line \\(i)")
        }
        ```
        """

        let config = AssistantTimelineRowConfiguration(
            text: markdown,
            isStreaming: false,
            canFork: false,
            onFork: nil
        )

        let view = AssistantTimelineRowContentView(configuration: config)
        let fitting = fittedTimelineSize(for: view, width: 338)

        #expect(fitting.width.isFinite)
        #expect(fitting.height.isFinite)
        #expect(fitting.height < 10_000)
    }

    @MainActor
    @Test func audioClipRowContentViewReportsFiniteFittingSize() {
        let config = AudioClipTimelineRowConfiguration(
            id: "audio-1",
            title: "Harness Clip",
            fileURL: URL(fileURLWithPath: "/tmp/harness-audio.wav"),
            audioPlayer: AudioPlayerService()
        )

        let view = AudioClipTimelineRowContentView(configuration: config)
        let fitting = fittedTimelineSize(for: view, width: 338)

        #expect(fitting.width.isFinite)
        #expect(fitting.height.isFinite)
        #expect(fitting.height < 10_000)
    }

    @MainActor
    @Test func thinkingRowContentViewExpandedReportsFiniteFittingSize() {
        let config = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: String(repeating: "reasoning line\n", count: 500)
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        let fitting = fittedTimelineSize(for: view, width: 338)

        #expect(fitting.width.isFinite)
        #expect(fitting.height.isFinite)
        #expect(fitting.height < 10_000)
    }

    @MainActor
    @Test func thinkingRowExpandedUsesCappedViewportHeight() {
        let config = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: String(repeating: "reasoning line\n", count: 900)
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        let fitting = fittedTimelineSize(for: view, width: 338)

        #expect(fitting.height < 280)
        #expect(fitting.height > 140)
    }

    @MainActor
    @Test func thinkingRowExpandedShrinksForShortText() {
        let short = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: "short thought"
        )
        let long = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: String(repeating: "reasoning line\n", count: 900)
        )

        let shortView = ThinkingTimelineRowContentView(configuration: short)
        let longView = ThinkingTimelineRowContentView(configuration: long)

        let shortSize = fittedTimelineSize(for: shortView, width: 338)
        let longSize = fittedTimelineSize(for: longView, width: 338)

        #expect(shortSize.height < longSize.height)
    }

    @MainActor
    @Test func thinkingRowShowsTextContent() throws {
        let config = ThinkingTimelineRowConfiguration(
            isDone: true,
            previewText: "Reviewing checklist for updates",
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 338)

        let textView = try #require(timelineAllTextViews(in: view).first {
            timelineRenderedText(of: $0).contains("Reviewing")
        })
        #expect(timelineRenderedText(of: textView) == "Reviewing checklist for updates")
    }

    @MainActor
    @Test func thinkingRowStreamingShowsLivePreviewText() throws {
        let config = ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: "Let me analyze this step by step",
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        let fitting = fittedTimelineSize(for: view, width: 338)

        // Should have nonzero height (spinner header + preview container)
        #expect(fitting.height > 20)

        // Preview text should be rendered in the thinking text view.
        let textView = try #require(timelineAllTextViews(in: view).first {
            timelineRenderedText(of: $0).contains("Let me analyze")
        })
        #expect(timelineRenderedText(of: textView).contains("Let me analyze"))
    }

    @MainActor
    @Test func thinkingRowStreamingWithEmptyPreviewHidesContainer() {
        let config = ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: "",
        )

        let view = ThinkingTimelineRowContentView(configuration: config)
        _ = fittedTimelineSize(for: view, width: 338)

        // No rendered text views should contain thinking text beyond the header.
        let textViews = timelineAllTextRenderViews(in: view)
        let rendered = textViews
            .map { timelineRenderedText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { $0 != "Thinking…" }
        #expect(rendered.isEmpty)
    }

    @MainActor
    @Test func thinkingRowStreamingUsesFixedViewportHeight() {
        let short = ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: "hmm",
        )
        let long = ThinkingTimelineRowConfiguration(
            isDone: false,
            previewText: String(repeating: "thinking about this problem ", count: 15),
        )

        let shortView = ThinkingTimelineRowContentView(configuration: short)
        let longView = ThinkingTimelineRowContentView(configuration: long)

        let shortSize = fittedTimelineSize(for: shortView, width: 338)
        let longSize = fittedTimelineSize(for: longView, width: 338)

        // Streaming uses a fixed viewport — cell height stays constant
        // regardless of content length, matching the tool row contract.
        #expect(
            shortSize.height == longSize.height,
            "Streaming bubble should use fixed height; short=\(shortSize.height) long=\(longSize.height)"
        )
    }

    @MainActor
    @Test func audioStateChangeReconfiguresAffectedAudioRows() async {
        let harness = makeTimelineHarness(sessionId: "session-a")

        let rows: [ChatItem] = [
            .audioClip(id: "audio-1", title: "Clip 1", fileURL: URL(fileURLWithPath: "/tmp/audio-1.wav"), timestamp: Date()),
            .systemEvent(id: "system-1", message: "separator"),
            .audioClip(id: "audio-2", title: "Clip 2", fileURL: URL(fileURLWithPath: "/tmp/audio-2.wav"), timestamp: Date()),
        ]
        let config = makeTimelineConfiguration(
            items: rows,
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        NotificationCenter.default.post(
            name: AudioPlayerService.stateDidChangeNotification,
            object: harness.audioPlayer,
            userInfo: [
                AudioPlayerService.previousPlayingItemIDUserInfoKey: "audio-1",
                AudioPlayerService.playingItemIDUserInfoKey: "audio-2",
                AudioPlayerService.previousLoadingItemIDUserInfoKey: "",
                AudioPlayerService.loadingItemIDUserInfoKey: "",
            ]
        )

        #expect(await waitForTimelineCondition(timeoutMs: 300) {
            await MainActor.run {
                harness.coordinator._audioStateRefreshCountForTesting == 1
            }
        })

        #expect(harness.coordinator._audioStateRefreshedItemIDsForTesting == ["audio-1", "audio-2"])
    }

    @MainActor
    @Test func audioStateChangeReconfiguresCorrelatedToolVoiceRows() async {
        let harness = makeTimelineHarness(sessionId: "session-a")

        let rows: [ChatItem] = [
            .toolCall(
                id: "tool-voice-1",
                tool: "example_tts_speak",
                argsSummary: "text: hi",
                outputPreview: "Voice message",
                outputByteCount: 13,
                isError: false,
                isDone: false
            ),
        ]
        let config = makeTimelineConfiguration(
            items: rows,
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        NotificationCenter.default.post(
            name: AudioPlayerService.stateDidChangeNotification,
            object: harness.audioPlayer,
            userInfo: [
                AudioPlayerService.previousPlayingItemIDUserInfoKey: "",
                AudioPlayerService.playingItemIDUserInfoKey: "audio-stream-tool-voice-1",
                AudioPlayerService.previousLoadingItemIDUserInfoKey: "",
                AudioPlayerService.loadingItemIDUserInfoKey: "",
            ]
        )

        #expect(await waitForTimelineCondition(timeoutMs: 300) {
            await MainActor.run {
                harness.coordinator._audioStateRefreshCountForTesting == 1
            }
        })

        #expect(harness.coordinator._audioStateRefreshedItemIDsForTesting == ["tool-voice-1"])
    }

    /// Elapsed time, pause and seek reach a playing voice row through UIKit
    /// observation; only a change of which item plays or loads reconfigures it.
    @MainActor
    @Test func progressTicksDontReconfigureToolVoiceRows() async {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let config = makeTimelineConfiguration(
            items: [
                .toolCall(
                    id: "tool-voice-1",
                    tool: "example_tts_speak",
                    argsSummary: "text: hi",
                    outputPreview: "Voice message",
                    outputByteCount: 13,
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
        harness.coordinator.apply(configuration: config, to: harness.collectionView)
        let player = harness.audioPlayer

        player._setPlaybackStateForTesting(playing: "tool-voice-1", loading: nil)
        #expect(await waitForTimelineCondition(timeoutMs: 300) {
            await MainActor.run { harness.coordinator._audioStateRefreshCountForTesting == 1 }
        })
        #expect(harness.coordinator._audioStateRefreshedItemIDsForTesting == ["tool-voice-1"])

        // Each of these publishes a progress tick for the playing row.
        player._setProgressForTesting(currentTime: 0, duration: 120)
        player.seek(to: 30)
        player.seek(to: 60)
        player.pause()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(harness.coordinator._audioStateRefreshCountForTesting == 1)

        player._setPlaybackStateForTesting(playing: nil, loading: nil)
        #expect(await waitForTimelineCondition(timeoutMs: 300) {
            await MainActor.run { harness.coordinator._audioStateRefreshCountForTesting == 2 }
        })
        #expect(harness.coordinator._audioStateRefreshedItemIDsForTesting == ["tool-voice-1"])
    }

    /// Starting or stopping read aloud updates the reply's speaker button;
    /// playback progress ticks must not relayout that reply four times a second.
    @MainActor
    @Test func readAloudRefreshesItsReplyOnStartAndStopButNotOnProgress() async {
        let harness = makeTimelineHarness(sessionId: "session-a")
        let config = makeTimelineConfiguration(
            items: [.assistantMessage(id: "reply-1", text: "Done.", timestamp: Date())],
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)
        let speechID = AudioPlayerService.speechPlaybackItemID(forMessageID: "reply-1")
        func post(_ userInfo: [String: String]) {
            NotificationCenter.default.post(
                name: AudioPlayerService.stateDidChangeNotification,
                object: harness.audioPlayer,
                userInfo: userInfo
            )
        }

        post([
            AudioPlayerService.previousPlayingItemIDUserInfoKey: "",
            AudioPlayerService.playingItemIDUserInfoKey: speechID,
            AudioPlayerService.previousLoadingItemIDUserInfoKey: speechID,
            AudioPlayerService.loadingItemIDUserInfoKey: "",
        ])
        #expect(await waitForTimelineCondition(timeoutMs: 300) {
            await MainActor.run { harness.coordinator._audioStateRefreshCountForTesting == 1 }
        })
        #expect(harness.coordinator._audioStateRefreshedItemIDsForTesting == ["reply-1"])

        // Progress ticks carry only the current IDs.
        for _ in 0..<3 {
            post([
                AudioPlayerService.playingItemIDUserInfoKey: speechID,
                AudioPlayerService.loadingItemIDUserInfoKey: "",
            ])
        }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(harness.coordinator._audioStateRefreshCountForTesting == 1)

        post([
            AudioPlayerService.previousPlayingItemIDUserInfoKey: speechID,
            AudioPlayerService.playingItemIDUserInfoKey: "",
            AudioPlayerService.previousLoadingItemIDUserInfoKey: "",
            AudioPlayerService.loadingItemIDUserInfoKey: "",
        ])
        #expect(await waitForTimelineCondition(timeoutMs: 300) {
            await MainActor.run { harness.coordinator._audioStateRefreshCountForTesting == 2 }
        })
    }

    @MainActor
    @Test func audioStateChangeFromDifferentPlayerIsIgnored() async {
        let harness = makeTimelineHarness(sessionId: "session-a")

        let rows: [ChatItem] = [
            .audioClip(id: "audio-1", title: "Clip 1", fileURL: URL(fileURLWithPath: "/tmp/audio-1.wav"), timestamp: Date()),
        ]
        let config = makeTimelineConfiguration(
            items: rows,
            sessionId: "session-a",
            reducer: harness.reducer,
            toolOutputStore: harness.toolOutputStore,
            toolArgsStore: harness.toolArgsStore,
            connection: harness.connection,
            scrollController: harness.scrollController,
            audioPlayer: harness.audioPlayer
        )
        harness.coordinator.apply(configuration: config, to: harness.collectionView)

        let otherPlayer = AudioPlayerService()
        NotificationCenter.default.post(
            name: AudioPlayerService.stateDidChangeNotification,
            object: otherPlayer,
            userInfo: [
                AudioPlayerService.previousPlayingItemIDUserInfoKey: "",
                AudioPlayerService.playingItemIDUserInfoKey: "audio-1",
                AudioPlayerService.previousLoadingItemIDUserInfoKey: "",
                AudioPlayerService.loadingItemIDUserInfoKey: "",
            ]
        )

        try? await Task.sleep(for: .milliseconds(80))
        #expect(harness.coordinator._audioStateRefreshCountForTesting == 0)
    }
}
