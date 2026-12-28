import Foundation
import Testing
import UIKit
@testable import Oppi

/// Pi Roam keeps a stopped run's waiting messages itself (`get_returned`, `take_returned`).
/// The phone moves them into its draft: on disk first, then ticked off on the host. The host
/// here holds the messages as Roam does and can lose an answer before or after acting on it.
@Suite("Messages a host returns when its run stops")
@MainActor
struct ReturnedMessagesTests {
    // MARK: - Stop

    @Test func stopPutsThemInFrontOfTheDraftOnDiskBeforeTheHostLetsGo() async throws {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.returned = [
            .init(id: "1", text: "first", file: "rs_1"),
            .init(id: "2", text: "As in @Fix login", carried: false),
            .init(id: "3", text: "third"),
        ]
        rig.wait(for: ["1", "2", "3"])
        rig.chat.composerSetText("typed")
        var stored: [String?] = []
        rig.host.beforeTake = { stored.append(rig.storedOnDisk?.text) }

        rig.chat.stopTurn()

        #expect(await rig.settles())
        #expect(rig.stops == 1)
        #expect(rig.draft.text == "first\n\nthird\n\ntyped")
        #expect(rig.draft.pendingAttachments.map(\.id) == ["rs_1"])
        #expect(stored == ["first\n\nthird\n\ntyped", "first\n\nthird\n\ntyped"], "on disk before each tick")
        #expect(rig.host.returned.map(\.id) == ["2"], "the one with links stays")
        #expect(rig.notices == ["1 message with links waits in Pi Roam"])
        #expect(rig.connection.extensionToast == nil, "a line in the chat, no sheet")
    }

    @Test func stopThatTimesOutStillBringsThemBack() async {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.returned = [.init(id: "1", text: "first")]
        rig.wait(for: ["1"])
        rig.stopError = CommandRequestError.timeout(command: "stop")

        rig.chat.stopTurn()

        #expect(await rig.settles())
        #expect(rig.draft.text == "first")
    }

    @Test func messagesOfAnEarlierDesktopStopStayOnTheDesktop() async {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.returned = [.init(id: "1", text: "the desktop's"), .init(id: "2", text: "the phone's")]
        rig.wait(for: ["2"])

        rig.chat.stopTurn()

        #expect(await rig.settles())
        #expect(rig.draft.text == "the phone's")
        #expect(rig.host.returned.map(\.id) == ["1"])
    }

    @Test func aSocketAsksNothingWithoutAStopFromThisPhone() async {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.returned = [.init(id: "1", text: "the desktop's")]
        await rig.connect()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { rig.asked.isEmpty })
    }

    /// The desktop has the chat open and takes a message first.
    @Test(arguments: [false, true])
    func messageTheDesktopTookFirstLeavesAnUntouchedDraft(typesMeanwhile: Bool) async {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.returned = [.init(id: "1", text: "taken"), .init(id: "2", text: "kept")]
        rig.wait(for: ["1", "2"])
        rig.chat.composerSetText("typed")
        rig.host.beforeTake = {
            rig.host.returned.removeAll { $0.id == "1" }
            if typesMeanwhile { rig.chat.composerSetText("changed") }
        }

        rig.chat.stopTurn()

        #expect(await rig.settles())
        #expect(rig.draft.text == (typesMeanwhile ? "changed" : "kept\n\ntyped"))
        #expect(rig.notices == (typesMeanwhile ? [] : ["1 waiting message went back to Pi Roam on your computer"]))
    }

    // MARK: - A socket that drops

    /// Dropped before or after the host acted on the first list, first tick or second tick: every
    /// message is in the draft or on the host at each step, and once in the draft at the end,
    /// after a new socket and after a relaunch.
    @Test(arguments: [1, 2, 3], [Fault.beforeActing, .afterActing])
    func droppedAnswerNeitherLosesNorDoublesAMessage(at step: Int, fault: Fault) async throws {
        for relaunches in [false, true] {
            let rig = await Rig()
            defer { rig.close() }
            rig.host.returned = [.init(id: "1", text: "one"), .init(id: "2", text: "two")]
            rig.wait(for: ["1", "2"])
            var count = 0
            rig.host.fault = { _ in
                count += 1
                return count == step ? fault : nil
            }
            rig.chat.stopTurn()
            #expect(await waitForMainActorCondition { count == step })
            await rig.chat.model.returnedMessagesTask?.value

            let draft = rig.storedOnDisk?.text ?? ""
            for item in [Host.Item(id: "1", text: "one"), .init(id: "2", text: "two")] {
                #expect(draft.contains(item.text) || rig.host.returned.contains { $0.id == item.id })
            }

            let next = relaunches ? await Rig(relaunching: rig) : rig
            defer { if relaunches { next.close() } }
            next.host.fault = nil
            await next.connect()
            #expect(await next.settles())
            #expect(next.draft.text == "one\n\ntwo")
            #expect(next.host.returned.isEmpty)
        }
    }

    /// Another chat took the focus: its socket knows other messages by the same ids. Or another
    /// controller of the same session, with its own copy of the draft.
    @Test(arguments: [false, true])
    func aChatThatLostTheFocusLeavesThemToTheNextOne(isSameSession: Bool) async {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.returned = [.init(id: "1", text: "kept")]
        rig.wait(for: ["1"])
        rig.host.beforeList = {
            _ = rig.connection.claimFocusedSession(isSameSession ? rig.chat.sessionId : "other")
        }

        rig.chat.stopTurn()

        #expect(await waitForMainActorCondition { rig.asked == ["get_returned"] })
        await rig.chat.model.returnedMessagesTask?.value
        #expect(rig.asked == ["get_returned"])
        #expect(rig.draft.text.isEmpty)
        #expect(rig.storedOnDisk?.returned == ReturnedMessageIDs(stopped: ["1"]), "for the next opening")
    }

    /// The Stop takes long and the socket drops: until the run ends, "not listed" says nothing.
    @Test func aSlowStopKeepsItsIDsUntilTheRunEnds() async {
        let rig = await Rig()
        defer { rig.close() }
        await rig.connect(running: true, queue: ["1"])
        rig.stopError = CommandRequestError.timeout(command: "stop")
        rig.chat.stopTurn()
        #expect(await waitForMainActorCondition { rig.asked.count == 1 })
        await rig.chat.model.returnedMessagesTask?.value

        await rig.connect(running: true)
        #expect(await waitForMainActorCondition { rig.asked.count == 2 })
        await rig.chat.model.returnedMessagesTask?.value
        #expect(rig.draft.returnedIDs.stopped == ["1"])
        #expect(rig.notices.isEmpty)

        rig.host.returned = [.init(id: "1", text: "waiting")]
        await rig.update(queue: [], entries: [])
        #expect(await rig.settles())
        #expect(rig.draft.text == "waiting")
    }

    // MARK: - The message draft is not what the field shows

    @Test(arguments: [true, false])
    func openQuestionKeepsItsAnswerAndTheDraftItsWords(returnsOne: Bool) async throws {
        let rig = await Rig()
        defer { rig.close() }
        rig.chat.setComposerText("draft")
        _ = rig.connection.askRequestStore.set(Self.question(rig.chat.sessionId), for: rig.chat.sessionId)
        // The bar shows the question, its field empty, before anybody can type an answer.
        #expect(await waitForMainActorCondition { rig.draft.mode == .ask })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { rig.draft.text.isEmpty })
        rig.chat.setComposerText("answer")
        if returnsOne { rig.host.returned = [.init(id: "1", text: "first")] }
        rig.wait(for: ["1"])

        rig.chat.stopTurn()

        #expect(await waitForMainActorCondition { rig.asked.contains("get_returned") })
        await rig.chat.model.returnedMessagesTask?.value
        #expect(rig.draft.text == "answer")
        #expect(rig.storedOnDisk?.text == (returnsOne ? "first\n\ndraft" : "draft"))
        rig.draft.setMode(.message)
        #expect(rig.draft.text == (returnsOne ? "first\n\ndraft" : "draft"))
    }

    @Test func aCallTicksNothingOffUntilTheDraftIsStoredAfterIt() async {
        let rig = await Rig()
        defer { rig.close() }
        rig.chat.composerSetText("draft")
        rig.draft.setAsideMessage()
        rig.host.returned = [.init(id: "1", text: "first")]
        rig.wait(for: ["1"])

        rig.chat.stopTurn()
        #expect(await waitForMainActorCondition { rig.draft.text == "first" })
        await rig.chat.model.returnedMessagesTask?.value
        #expect(rig.host.returned.map(\.id) == ["1"], "nothing is on disk during a call")

        rig.draft.restoreSetAsideMessage()
        rig.chat.bringBackReturnedMessages()
        #expect(await rig.settles())
        #expect(rig.storedOnDisk?.text == "draft\n\nfirst")
        #expect(rig.host.returned.isEmpty)
    }

    @Test func aFailedWriteTicksNothingOffAndRemovesNothing() async throws {
        let rig = await Rig()
        defer { rig.close() }
        try rig.breakDisk()
        rig.host.returned = [.init(id: "1", text: "first")]
        rig.host.queue = ["7"]
        rig.wait(for: ["1", "7"])

        rig.chat.stopTurn()
        #expect(await waitForMainActorCondition { rig.draft.text == "first" })
        await rig.chat.model.returnedMessagesTask?.value
        #expect(rig.host.returned.map(\.id) == ["1"])

        await #expect(throws: (any Error).self) { try await rig.edit("7", "waiting") }
        #expect(rig.draft.text == "first", "the message still waits, so its words leave again")
        #expect(rig.host.queue == ["7"])

        try rig.repairDisk()
        rig.host.queue = []
        await rig.connect()
        #expect(await rig.settles())
        #expect(rig.storedOnDisk?.text == "first")
        #expect(rig.host.returned.isEmpty)
    }

    @Test func aMessageSentWhileItsTickIsOutLeavesNoDraft() async throws {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.returned = [.init(id: "1", text: "first")]
        rig.wait(for: ["1"])
        rig.host.fault = { $0 == "take_returned" ? .beforeActing : nil }
        rig.chat.stopTurn()
        #expect(await waitForMainActorCondition { rig.asked.contains("take_returned") })
        await rig.chat.model.returnedMessagesTask?.value

        let sent = try #require(rig.draft.beginSubmission(draftClearance: .afterSuccess))
        rig.draft.clearVisibleDraftForDispatchedSubmission(sent)
        rig.draft.completeSubmission(sent)
        #expect(rig.draft.text.isEmpty)
        #expect(await waitForMainActorCondition { rig.storedOnDisk?.words == .empty }, "the sent words are no draft")

        rig.host.fault = nil
        await rig.connect()
        #expect(await rig.settles())
        #expect(rig.host.returned.isEmpty)
        #expect(rig.draft.text.isEmpty)
    }

    @Test func aSendOnItsWayDoesNotComeBackWithThem() async throws {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.returned = [.init(id: "1", text: "first")]
        rig.wait(for: ["1"])
        rig.chat.composerSetText("sent")
        let sent = try #require(rig.draft.beginSubmission(draftClearance: .afterSuccess))
        rig.draft.clearVisibleDraftForDispatchedSubmission(sent)

        rig.chat.stopTurn()
        #expect(await waitForMainActorCondition { rig.asked.contains("get_returned") })
        rig.draft.completeSubmission(sent)

        #expect(await rig.settles())
        #expect(rig.draft.text == "first")
    }

    /// A take writes its own prefix and words over the draft with every new word.
    @Test func aDictationUnderWayGoesOnBehindThem() async {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.returned = [.init(id: "1", text: "first")]
        rig.wait(for: ["1"])
        rig.chat.composerSetText("typed and spo")
        rig.chat.model.composerTextBeforeRecording = "typed "

        rig.chat.stopTurn()

        #expect(await rig.settles())
        #expect(rig.draft.text == "first\n\ntyped and spo")
        #expect(rig.chat.model.composerTextBeforeRecording == "first\n\ntyped ")
    }

    // MARK: - Went back to the desktop

    /// Says so only when the chat shows the host's state and neither its queue nor its transcript
    /// has the message.
    @Test(arguments: [Seen.nowhere, .inTheQueue, .inTheChat])
    func aMessageNeitherReturnedNorSeenWentBackToTheDesktop(seen: Seen) async {
        let rig = await Rig()
        defer { rig.close() }
        await rig.connect(running: true, queue: ["1"])

        rig.chat.stopTurn()
        #expect(await waitForMainActorCondition { rig.asked == ["get_returned"] })
        await rig.chat.model.returnedMessagesTask?.value
        #expect(rig.notices.isEmpty, "the queue still shows it")

        await rig.update(
            queue: seen == .inTheQueue ? ["1"] : [],
            entries: seen == .inTheChat ? [Wire.user(2, "waiting")] : []
        )
        #expect(await waitForMainActorCondition { rig.asked == ["get_returned", "get_returned"] })
        await rig.chat.model.returnedMessagesTask?.value
        #expect(rig.notices == (seen == .nowhere ? ["1 waiting message went back to Pi Roam on your computer"] : []))
        #expect(rig.draft.returnedIDs.stopped == (seen == .inTheQueue ? ["1"] : []))
    }

    // MARK: - Edit

    @Test func editPutsTheMessageOnDiskThenTakesItOutOfTheQueue() async throws {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.queue = ["7"]
        rig.chat.composerSetText("typed")
        var stored: ComposerDraftPayload?
        rig.host.beforeRemove = { stored = rig.storedOnDisk }

        try await rig.edit("7", "waiting", file: "rs_7")

        #expect(stored?.text == "waiting\n\ntyped")
        #expect(stored?.returned == ReturnedMessageIDs(inDraft: ["7"]), "the id is in the same write")
        #expect(rig.draft.text == "waiting\n\ntyped")
        #expect(rig.draft.pendingAttachments.map(\.id) == ["rs_7"])
        #expect(rig.host.queue.isEmpty)
        #expect(rig.storedOnDisk?.returned == nil)
    }

    @Test func editOfAMessageAlreadySentTakesItsWordsOutAgain() async {
        let rig = await Rig()
        defer { rig.close() }
        rig.chat.composerSetText("typed")
        await #expect(throws: (any Error).self) { try await rig.edit("7", "waiting") }
        #expect(rig.draft.text == "typed")
        #expect(rig.draft.returnedIDs.isEmpty)
    }

    /// The lost answer was a yes, so "already sent" to the second Edit means nothing: the words
    /// stay. He cleared them meanwhile: the second Edit puts them back, for good.
    @Test(arguments: [false, true])
    func editAfterALostAnswerKeepsTheWords(clearsMeanwhile: Bool) async {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.queue = ["7"]
        rig.host.fault = { _ in .afterActing }
        await #expect(throws: (any Error).self) { try await rig.edit("7", "waiting") }
        #expect(rig.draft.text == "waiting")
        if clearsMeanwhile { rig.draft.clearMessage() }

        // Refused before it ran: still no answer to the first.
        rig.host.fault = { _ in .refuse("That queue request timed out before it could run.") }
        await #expect(throws: (any Error).self) { try await rig.edit("7", "waiting") }
        #expect(rig.draft.returnedIDs.inDraft == ["7"])
        rig.host.fault = nil
        await #expect(throws: (any Error).self) { try await rig.edit("7", "waiting") }
        #expect(rig.draft.text == "waiting", "once, and not taken out")
        #expect(rig.draft.returnedIDs.isEmpty)
    }

    @Test func editAfterARelaunchBetweenSaveAndAnswerAddsNothingTwice() async throws {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.queue = ["7"]
        rig.host.fault = { _ in .beforeActing }
        await #expect(throws: (any Error).self) { try await rig.edit("7", "waiting") }

        let next = await Rig(relaunching: rig)
        defer { next.close() }
        next.host.fault = nil
        await next.connect(running: true, queue: ["7"])
        #expect(await waitForMainActorCondition { next.asked.contains("take_returned") })
        await next.chat.model.returnedMessagesTask?.value
        #expect(next.draft.returnedIDs.inDraft == ["7"], "it still waits")

        try await next.edit("7", "waiting")
        #expect(next.draft.text == "waiting")
        #expect(next.host.queue.isEmpty)
    }

    /// Edit's answer was lost, then Stop returned the message: its words are in the draft already.
    @Test func stopAfterALostEditAddsNothingTwice() async {
        let rig = await Rig()
        defer { rig.close() }
        rig.host.queue = ["7"]
        rig.host.fault = { _ in .beforeActing }
        await #expect(throws: (any Error).self) { try await rig.edit("7", "waiting") }
        rig.host.fault = nil
        rig.host.queue = []
        rig.host.returned = [.init(id: "7", text: "waiting")]
        rig.wait(for: ["7"])

        rig.chat.stopTurn()

        #expect(await rig.settles())
        #expect(rig.draft.text == "waiting")
        #expect(rig.host.returned.isEmpty)
    }

    @Test func aMessageWithLinksOffersOnlyRemove() async {
        let rig = await Rig()
        defer { rig.close() }
        rig.connection.messageQueueStore.apply(MessageQueueState(version: 1, steering: [], followUp: [
            MessageQueueItem(id: "links", message: "As in @Fix login", carried: false, createdAt: 1),
            MessageQueueItem(id: "plain", message: "Plain", createdAt: 2),
        ]), for: rig.chat.sessionId)
        let view = MessageQueueView(presentation: .drawer)
        view.apply(rig.chat.messageQueueSurfaceConfiguration, themeID: .dark)
        view.layoutIfNeeded()

        func identifiers(_ root: UIView) -> [String] {
            [root.accessibilityIdentifier].compactMap { $0 } + root.subviews.flatMap(identifiers)
        }
        let buttons = identifiers(view).filter { $0.contains(".edit.") || $0.contains(".remove.") }
        #expect(Set(buttons) == [
            "chat.messageQueue.remove.links", "chat.messageQueue.edit.plain", "chat.messageQueue.remove.plain",
        ])
    }

    // MARK: - Support

    enum Seen { case nowhere, inTheQueue, inTheChat }

    enum Fault: Equatable {
        /// The socket drops before the host reads the command, or after it acted on it.
        case beforeActing, afterActing
        case refuse(String)
    }

    private static func question(_ sessionId: String) -> AskRequest {
        AskRequest(
            id: "ask", sessionId: sessionId,
            questions: [AskQuestion(id: "q", question: "Proceed?", options: [], multiSelect: false)],
            allowCustom: true, timeout: nil
        )
    }

    /// Roam's side: what waits, what a Stop returned, and what becomes of an answer.
    @MainActor
    final class Host {
        struct Item {
            let id: String
            let text: String
            var carried = true
            var file: String?
        }

        var queue: [String] = []
        var returned: [Item] = []
        var fault: ((String) -> Fault?)?
        var beforeList: () -> Void = {}
        var beforeTake: () -> Void = {}
        var beforeRemove: () -> Void = {}

        func run(_ message: ClientMessage) -> Result<JSONValue, CommandRequestError>? {
            switch message {
            case .getReturned:
                beforeList()
                return .success(["items": .array(returned.map { item in
                    var fields: [String: JSONValue] = [
                        "id": .string(item.id), "message": .string(item.text), "carried": .bool(item.carried),
                    ]
                    if let file = item.file {
                        fields["attachments"] = [[
                            "type": "attachment", "id": .string(file), "source": "upload", "name": "spec.txt",
                            "mimeType": "text/plain", "sizeBytes": 0, "kind": "unknown",
                        ]]
                    }
                    return .object(fields)
                })])
            case .takeReturned(let id, _):
                beforeTake()
                let index = returned.firstIndex { $0.id == id }
                if let index { returned.remove(at: index) }
                return .success(["taken": .bool(index != nil)])
            case .removeQueuedMessage(let id, _):
                beforeRemove()
                guard let index = queue.firstIndex(of: id) else {
                    return .failure(.rejected(command: "remove_queued_message", reason: "That message was already sent."))
                }
                queue.remove(at: index)
                return .success([:])
            default:
                return nil
            }
        }
    }

    @MainActor
    final class Rig {
        let connection: ServerConnection
        let chat: ChatViewController
        let host: Host
        let dir: URL
        private let store: ComposerDraftStore
        private let window: UIWindow
        private(set) var stops = 0
        private(set) var asked: [String] = []
        var stopError: Error?

        var draft: ChatComposerDraftController { chat.composerDraftController }

        /// `relaunching`: another launch of the app, with the first one's draft files and host.
        init(relaunching first: Rig? = nil) async {
            let sessionId = first?.chat.sessionId ?? "returned-\(UUID().uuidString)"
            host = first?.host ?? Host()
            dir = first?.dir ?? FileManager.default.temporaryDirectory
                .appending(path: sessionId, directoryHint: .isDirectory)
            store = Self.makeStore(in: dir)
            await store.load()
            (connection, _) = await makeTestConnection(sessionId: sessionId, fingerprint: "srv-roam")
            connection.setPreviewServerId("srv-roam")
            connection.setSplitStreamCapabilitiesForTesting()
            connection.serverCapabilities?.sessionCommands = .init(version: 1, commands: [
                "prompt", "stop", "get_queue", "get_state", "remove_queued_message", "get_returned", "take_returned",
            ])
            connection._connectStreamForTesting = { [weak connection] in
                connection?.wsClient?._setStatusForTesting(.connected)
                return AsyncStream { _ in }
            }
            connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1"))
            chat = ChatViewController(
                sessionId: sessionId, connection: connection, navigation: SceneNavigation(),
                historyPort: FakeChatSessionHistory()
            )
            window = makeSceneWindow()
            window.traitOverrides.appRootEnvironment = makeTestAppRoot(composerDraftStore: store)
            connection._sendMessageForTesting = { [weak self] in self?.answer($0) }
            window.rootViewController = UINavigationController(rootViewController: chat)
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            chat.attachComposerDraftIfPossible()
            chat.actionHandler._sendStopForTesting = { [weak self] _ in
                self?.stops += 1
                if let error = self?.stopError { throw error }
            }
            #expect(await waitForMainActorCondition { self.chat.sessionManager.ownsFocusClaim })
        }

        func close() {
            hideTestWindow(window)
            connection.disconnectStream()
            try? FileManager.default.removeItem(at: dir)
        }

        private func answer(_ message: ClientMessage) {
            let requestId: String
            switch message {
            case .getReturned(let id?), .takeReturned(_, let id?), .removeQueuedMessage(_, let id?): requestId = id
            default: return
            }
            asked.append(message.typeLabel)
            let fault = host.fault?(message.typeLabel)
            let result: Result<JSONValue, CommandRequestError>? = switch fault {
            case .beforeActing: nil
            case .refuse(let reason): .failure(.rejected(command: message.typeLabel, reason: reason))
            case .afterActing, nil: host.run(message)
            }
            switch fault == .afterActing ? nil : result {
            case .success(let data):
                _ = connection.commands.resolveCommandResult(
                    command: message.typeLabel, requestId: requestId, success: true, data: data, error: nil
                )
            case .failure(.rejected(_, let reason)):
                _ = connection.commands.resolveCommandResult(
                    command: message.typeLabel, requestId: requestId, success: false, data: nil, error: reason
                )
            default:
                connection.commands.failAllCommands(error: WebSocketError.notConnected)
            }
        }

        /// The queue the phone shows as it stops.
        func wait(for ids: [String]) {
            connection.messageQueueStore.apply(MessageQueueState(version: 1, steering: [], followUp: ids.map {
                MessageQueueItem(id: $0, message: "waiting", createdAt: 1)
            }), for: chat.sessionId)
        }

        func edit(_ id: String, _ text: String, file: String? = nil) async throws {
            let edit = try #require(chat.messageQueueSurfaceConfiguration.onEditItem)
            try await edit(MessageQueueItem(id: id, message: text, attachments: file.map {
                [ChatAttachmentRef(
                    type: "attachment", id: $0, source: .upload, name: "note.txt",
                    mimeType: "text/plain", sizeBytes: 0, sha256: nil, kind: .unknown, workspacePath: nil
                )]
            }, createdAt: 1))
        }

        /// Everything the phone began is done.
        func settles() async -> Bool {
            _ = await waitForMainActorCondition(timeout: .seconds(5)) { !self.asked.isEmpty && self.draft.returnedIDs.isEmpty }
            // On a slow machine the wait can end first: what counts is how it stands once the work is done.
            await chat.model.returnedMessagesTask?.value
            return !asked.isEmpty && draft.returnedIDs.isEmpty
        }

        /// A new socket: `connected`, then the conversation's first frame.
        func connect(running: Bool = false, queue: [String] = []) async {
            var session = makeTestSession(id: chat.sessionId, workspaceId: "w1", status: running ? .busy : .ready)
            session.engine = .durable
            let run: JSONValue = running ? ["run": ["taskId": 14, "inputs": [1]]] : [:]
            await show([
                .connected(session: session),
                .conversationStream(.snapshot(.init(
                    conversationId: 7, head: 0, hasOlder: false, entries: [],
                    docs: ["pi.live": run, "pi.inbox": Wire.queue(followUp: queue.map { ($0, "waiting") })]
                ))),
            ])
        }

        /// The run ends, with the queue and the transcript it left.
        func update(queue: [String], entries: [ConversationEntryView]) async {
            await show([.conversationStream(.update(.init(
                conversationId: 7, entries: entries,
                docs: [
                    "pi.live": [.delete([.key("run")])],
                    "pi.inbox": [.set([.key("followUp")], queue.isEmpty ? [] : [
                        ["id": .string(queue[0]), "message": "waiting", "createdAt": 0],
                    ])],
                ]
            )))])
        }

        private func show(_ messages: [ServerMessage]) async {
            let changes = chat.sessionManager.hostStateChanges
            for message in messages {
                connection.routeStreamMessage(StreamMessage(
                    sessionId: chat.sessionId, seq: nil, currentSeq: nil, message: message
                ))
            }
            #expect(await waitForMainActorCondition { self.chat.sessionManager.hostStateChanges > changes })
            chat.view.layoutIfNeeded()
        }

        var notices: [String] {
            chat.reducer.items.compactMap { item in
                if case .systemEvent(_, let message) = item, message.contains("Pi Roam") { message } else { nil }
            }
        }

        /// What another launch would read now: the draft in either file, the newer first.
        var storedOnDisk: ComposerDraftPayload? {
            struct Document: Decodable {
                var records: [ComposerDraftRecord]?
                var activeRecord: ComposerDraftRecord?
            }
            return ["drafts.json", "active-draft-fallback-v2.json"]
                .compactMap { try? Data(contentsOf: dir.appending(path: $0)) }
                .compactMap { try? JSONDecoder().decode(Document.self, from: $0) }
                .flatMap { ($0.records ?? []) + [$0.activeRecord].compactMap { $0 } }
                .max { $0.revision < $1.revision }?.payload
        }

        func breakDisk() throws {
            try FileManager.default.removeItem(at: dir)
            try Data().write(to: dir)
        }

        func repairDisk() throws {
            try FileManager.default.removeItem(at: dir)
        }

        private static func makeStore(in dir: URL) -> ComposerDraftStore {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return ComposerDraftStore(
                fileURL: dir.appending(path: "drafts.json", directoryHint: .notDirectory),
                saveDelay: .milliseconds(10)
            )
        }
    }
}
