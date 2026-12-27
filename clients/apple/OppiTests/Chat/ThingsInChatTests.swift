import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// What a chat's server offers behind "+", and a thing of its sent to a chat: as a chip in the message field, on the
/// wire, and as a card in the chat (`capabilities.chatOffers`). The entries are those `oppi-roam` answers.
@Suite("Things in a chat", .serialized)
@MainActor
struct ThingsInChatTests {
    private nonisolated static let server = "sha256:orchard"
    private static let plan = ThingCard(title: "Garden plan", symbol: "rectangle.3.group", type: "Board", link: link("plan"))
    private static let route = ThingCard(title: "Route", symbol: "rectangle.3.group", type: "Board", link: link("route"))
    private nonisolated static func link(_ thing: String, server: String = server) -> String { "oppi://thing/\(thing)?server=\(server)" }
    private static let own = ["Photo Library", "Camera", "Choose File"]

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    // MARK: "+"

    @Test func plusShowsWhatTheServerOffersAfterTheAppsOwnAndATapOpensTheLinkItAnswers() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        rig.answers["GET offers"] = (200, #"{"offers":[{"id":"acme.trellis.plan","title":"Trellis","symbol":"rectangle.3.group"}]}"#)
        rig.answers["POST offers/acme.trellis.plan"] = (200, #"{"link":"\#(Self.link("plan"))"}"#)
        #expect(rig.plus == Self.own)
        rig.connect()
        #expect(await eventually { rig.plus == Self.own + ["Trellis"] })

        rig.tap("Trellis")
        #expect(await eventually { !rig.opened.requests.isEmpty })
        #expect(rig.opened.requests == [.thing(ThingOpen(serverId: Self.server, sourceServerID: Self.server, thingId: "plan"))])
        #expect(await eventually { rig.chat.model.openingOffer == nil })
        #expect(rig.alert == nil)

        // Away for a while, its answer isn't known: what was offered stays. Back without it, it goes.
        let capabilities = rig.connection.serverCapabilities
        rig.connection.serverCapabilities = nil
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.plus == Self.own + ["Trellis"])
        rig.connection.serverCapabilities = capabilities
        rig.connection.serverCapabilities?.chatOffers = nil
        #expect(await eventually { rig.plus == Self.own })
    }

    /// iOS 26.0 and 26.1 open no page of a thing.
    @Test func nothingIsOfferedWhereItsPageCannotBeDrawn() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        rig.answers["GET offers"] = (200, #"{"offers":[{"id":"acme.trellis.plan","title":"Trellis","symbol":"rectangle.3.group"}]}"#)
        rig.connect()
        #expect(await eventually { !rig.chat.model.offers.isEmpty })
        rig.chat.loadOffersIfNeeded(draws: ["file", "page"])
        #expect(rig.chat.model.offers.isEmpty)
    }

    /// An Oppi server, or a plugin from before this.
    @Test func plusIsAsBeforeWhereTheServerOffersNothing() async throws {
        let rig = try await ChatRig(offers: false)
        defer { rig.close() }
        rig.connect()
        #expect(await eventually { rig.chat.sessionManager.showsHostState })
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.plus == Self.own)
        #expect(rig.asked.isEmpty, "it was asked for what it doesn't know")
    }

    @Test func aRefusalSaysTheServersWordsAndCanvasIsStillThere() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        rig.answers["GET offers"] = (200, #"{"offers":[{"id":"full","title":"Trellis","symbol":"rectangle.3.group"}]}"#)
        rig.answers["POST offers/full"] = (400, #"{"error":"The trellis is full."}"#)
        rig.connect()
        #expect(await eventually { rig.plus.last == "Trellis" })
        rig.tap("Trellis")
        #expect(await eventually { rig.alert?.message == "The trellis is full." })
        #expect(rig.alert?.title == "Can\u{2019}t Open Trellis")
        #expect(rig.opened.requests.isEmpty)
        #expect(rig.plus == Self.own + ["Trellis"])
    }

    @Test func whatIsNotThereAnyMoreGoesFromPlusOnceATapFindsItGone() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        rig.answers["GET offers"] = (200, #"{"offers":[{"id":"gone","title":"Trellis","symbol":"rectangle.3.group"}]}"#)
        rig.answers["POST offers/gone"] = (404, #"{"error":"Not found"}"#)
        rig.connect()
        #expect(await eventually { rig.plus.last == "Trellis" })
        rig.answers["GET offers"] = (200, #"{"offers":[]}"#)
        rig.tap("Trellis")
        #expect(await eventually { rig.alert?.title == "Can\u{2019}t Open Trellis" && rig.plus == Self.own })
    }

    @Test func anAnswerThatIsLateOrLeadsElsewhereOpensNothing() async throws {
        let offer = ChatOffer(id: "o", title: "Trellis", symbol: "leaf")
        let answer = OSAllocatedUnfairLock(initialState: "")
        let scope = TestURLProtocol.routeScope { request in
            let link = answer.withLock { $0 }
            if link == "late" { Thread.sleep(forTimeInterval: 1) }
            if link == "gone" { throw URLError(.cannotConnectToHost) }
            return try mockJSONResponse(json: #"{"link":"\#(link)"}"#, for: request)
        }
        defer { scope.end() }
        let api = makeTestURLProtocolClient()
        func words(_ link: String, limit: Duration = .seconds(10)) async -> String? {
            answer.withLock { $0 = link }
            if case .failure(let why) = await ChatViewController.link(of: offer, in: "s", on: Self.server, api: api, limit: limit) { return why.words }
            return nil
        }
        #expect(await words(Self.link("plan")) == nil)
        #expect(await words("late", limit: .milliseconds(100)) == "Your computer took too long to answer. Try again.")
        #expect(await words("gone") == "Your computer can\u{2019}t be reached.")
        for wrong in [Self.link("plan", server: "sha256:other"), "oppi://thing/plan", "oppi://session/s?server=\(Self.server)", "https://evil.example/"] {
            #expect(await words(wrong) == "Your computer answered with something Oppi can\u{2019}t open.", "\(wrong)")
        }
        guard case .failure = await ChatViewController.link(of: offer, in: "s", on: Self.server, api: nil) else {
            Issue.record("opened without a connection")
            return
        }
    }

    // MARK: The chip

    @Test func aHandedThingJoinsTheDraftThatIsThereAndOutlivesTheChat() async throws {
        let rig = try await ChatRig(draft: "Look at this.")
        defer { rig.close() }
        rig.root.navigation.panes.hand(Self.plan, to: rig.sessionId)
        rig.root.navigation.panes.hand(Self.route, to: rig.sessionId)
        rig.root.navigation.panes.hand(Self.plan, to: rig.sessionId)
        rig.connect()
        let draft = rig.chat.composerDraftController
        #expect(await eventually { draft.repoPointers.count == 2 })
        #expect(draft.text == "Look at this.")
        #expect(draft.repoPointers.compactMap(\.thing) == [Self.route, Self.plan])
        #expect(rig.root.navigation.panes.handedThings(for: rig.sessionId).isEmpty, "handed once")

        let key = try #require(rig.chat.composerDraftKey)
        let reopened = ChatComposerDraftController()
        reopened.attach(store: rig.root.composerDraftStore, key: key, isEphemeral: false)
        #expect(reopened.text == "Look at this." && reopened.repoPointers.compactMap(\.thing) == [Self.route, Self.plan])

        // Its chip, and the way to take it out again.
        let strip = rig.chat.composer.bar.filePillStrip
        #expect(await eventually { Self.labels(in: strip).contains("Garden plan") })
        let remove = try #require(Self.find("chat.thing.chip.remove", in: strip) as? UIButton)
        remove.sendActions(for: .touchUpInside)
        #expect(await eventually { draft.repoPointers.compactMap(\.thing) == [Self.plan] })
        #expect(draft.text == "Look at this.")
    }

    /// An app from before things reads the same file: a kind it doesn't know would cost it every draft.
    @Test func aSavedDraftKeepsThingsApartFromFiles() throws {
        let file = ComposerDraftRepoPointer(path: "beds.csv", isDirectory: false, kind: .workspaceFile, displayPrefix: nil)
        var payload = ComposerDraftPayload(text: "Look", repoPointers: [file, ComposerDraftRepoPointer(thing: Self.plan)])
        payload.unconfirmed = UnconfirmedTurn(
            clientTurnId: "t", behavior: .steer, message: "Look", attachments: nil, context: [PromptContextItem(thing: Self.plan)], after: 7
        )
        let data = try JSONEncoder().encode(payload)
        #expect(try JSONDecoder().decode(ComposerDraftPayload.self, from: data) == payload)
        let saved = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((saved["repoPointers"] as? [[String: Any]])?.map { $0["path"] as? String } == ["beds.csv"])
        #expect((saved["things"] as? [[String: Any]])?.map { $0["title"] as? String } == ["Garden plan"])
    }

    // MARK: Sending

    @Test func aThingGoesAlongAsAMentionAndARefusalSaysWhyAndKeepsTheMessage() async throws {
        let rig = try await ChatRig(draft: "Look at this.")
        defer { rig.close() }
        rig.root.navigation.panes.hand(Self.plan, to: rig.sessionId)
        rig.connect()
        let draft = rig.chat.composerDraftController
        #expect(await eventually { !draft.repoPointers.isEmpty })
        rig.onPrompt = { requestId, _ in
            rig.send(.commandResult(
                command: "prompt", requestId: requestId, success: false, data: nil,
                error: "\u{201C}Garden plan\u{201D} isn\u{2019}t there any more. Take it out of the message to send it.", code: nil
            ))
        }
        rig.chat.sendPrompt()
        #expect(await eventually {
            rig.errors == ["Failed to send: \u{201C}Garden plan\u{201D} isn\u{2019}t there any more. Take it out of the message to send it."]
        })
        let prompt = try JSONEncoder().encode(#require(rig.prompts.first))
        let wire = try #require(JSONSerialization.jsonObject(with: prompt) as? [String: Any])
        #expect(wire["message"] as? String == "Look at this.", "nothing of the thing is written into the words")
        #expect(wire["mentions"] as? [[String: String]] == [[
            "title": "Garden plan", "symbol": "rectangle.3.group", "type": "Board", "link": Self.link("plan"),
        ]])
        #expect(wire["context"] == nil)
        #expect(await eventually { draft.text == "Look at this." && draft.repoPointers.compactMap(\.thing) == [Self.plan] })
        #expect(rig.userRows.isEmpty)

        // Sent, both are gone from the field and the row has the card.
        rig.onPrompt = { requestId, turn in
            rig.send(.turnAck(command: "prompt", clientTurnId: turn, stage: .dispatched, requestId: requestId, duplicate: false))
        }
        rig.chat.sendPrompt()
        #expect(await eventually { draft.text.isEmpty && draft.repoPointers.isEmpty && rig.userRows.count == 1 })
        #expect(rig.userRows.first?.things == [Self.plan])
        let key = try #require(rig.chat.composerDraftKey)
        #expect(await eventually { rig.root.composerDraftStore.record(for: key) == nil })

        // The server's entry takes the row's place: its words end with the thing's name.
        rig.commit(Self.message(1201, text: "Look at this. @Garden plan", things: [Self.block(Self.plan, still: "image-1201-0-2")]))
        #expect(await eventually { rig.userRows.first?.things.first?.still == "image-1201-0-2" })
        #expect(rig.userRows.map(\.text) == ["Look at this."])
    }

    /// The server takes a turn once, whatever comes with it: another thing needs a turn of its own.
    @Test func aTurnNobodyConfirmedIsSentAgainOnlyWithTheSameThings() async throws {
        let (connection, pipe) = makeEventFlowAckTestConnection(timeout: .milliseconds(40))
        defer { _ = pipe }
        let handler = ChatActionHandler()
        var turns: [String?] = [], last: UnconfirmedTurn?
        connection._sendMessageForTesting = { message in
            if case .prompt(_, _, _, _, _, let turn) = message, turns.last != turn { turns.append(turn) }
        }
        for things in [[Self.plan], [Self.plan], [Self.route], []] {
            let context = things.map(PromptContextItem.init(thing:))
            let sent = turns.count
            _ = handler.sendPrompt(
                text: "Look", attachments: [], context: context, again: last, isBusy: false, connection: connection,
                reducer: TimelineReducer(), sessionId: "s1", onUnconfirmed: { last = $0 }
            )
            #expect(await eventually { !handler.isSending })
            #expect(turns.count == (things == [Self.plan] && sent == 1 ? 1 : sent + 1), "\(things.map(\.title))")
        }
        #expect(Set(turns).count == 3, "the same message with the same thing keeps its turn, any other has its own")
    }

    /// By then the agent often works on it already. A server with places knows a turn by its id alone; an Oppi server
    /// refuses the id with another way to send it (`turn-delivery.test.ts`), and a bare one it doesn't know while it works.
    @Test(arguments: [true, false])
    func aTurnNobodyConfirmedKeepsItsIdWhenItGoesToABusyAgent(hasPlaces: Bool) async throws {
        let (connection, pipe) = makeEventFlowAckTestConnection(timeout: .milliseconds(40))
        connection.setSplitStreamCapabilitiesForTesting()
        if hasPlaces { connection.serverCapabilities?.places = .init(version: 2) }
        #expect(connection.hasPlaces == hasPlaces)
        let handler = ChatActionHandler()
        var frames: [String] = [], ids: [String] = [], answer = "", last: UnconfirmedTurn?
        connection._sendMessageForTesting = { message in
            guard case .prompt(_, _, _, let behavior, let request?, let turn?) = message else { return }
            if !ids.contains(turn) { ids.append(turn) }
            let frame = "\(ids.firstIndex(of: turn)!) \(behavior?.rawValue ?? "bare")"
            guard frames.last != frame else { return }
            frames.append(frame)
            @MainActor func say(_ message: ServerMessage) { pipe.handle(message, sessionId: "s1") }
            if answer == "has it" || (answer == "never got it" && behavior != nil) {
                say(.turnAck(command: "prompt", clientTurnId: turn, stage: .dispatched, requestId: request, duplicate: answer == "has it"))
            } else if answer == "never got it" {
                say(.commandResult(command: "prompt", requestId: request, success: false, data: nil, error: "busy", code: nil))
            }
        }
        func send(_ words: String, busy: StreamingBehavior?, answer now: String) async -> [String] {
            (frames, answer) = ([], now)
            _ = handler.sendPrompt(
                text: words, attachments: [], again: last, isBusy: busy != nil, busyStreamingBehavior: busy ?? .steer,
                connection: connection, reducer: TimelineReducer(), sessionId: "s1",
                onSendSucceeded: { last = nil }, onUnconfirmed: { last = $0 }
            )
            #expect(await eventually { !handler.isSending })
            return frames
        }
        #expect(await send("One", busy: nil, answer: "") == ["0 bare"])
        #expect(await send("One", busy: .steer, answer: "has it") == [hasPlaces ? "0 steer" : "0 bare"])
        // Confirmed now: the same words once more are another message.
        #expect(await send("One", busy: .steer, answer: "has it") == ["1 steer"])

        #expect(await send("Two", busy: nil, answer: "") == ["2 bare"])
        #expect(await send("Two", busy: .steer, answer: "never got it") == (hasPlaces ? ["2 steer"] : ["2 bare", "3 steer"]))

        ids = []
        #expect(await send("Three", busy: .steer, answer: "") == ["0 steer"])
        #expect(await send("Three", busy: nil, answer: "has it") == [hasPlaces ? "0 bare" : "0 steer"])
        #expect(await send("Four", busy: .steer, answer: "") == ["1 steer"])
        #expect(await send("Four", busy: .followUp, answer: "has it") == [hasPlaces ? "1 followUp" : "2 followUp"])
    }

    @Test func aMessageWithAnUploadThatNobodyConfirmedGoesAgainWithTheSameUpload() async throws {
        let rig = try await ChatRig(draft: "Look at this.")
        defer { rig.close() }
        rig.connect()
        let draft = rig.chat.composerDraftController
        #expect(await eventually { rig.chat.composerDraftKey != nil && draft.text == "Look at this." })
        #expect(draft.setPendingAttachments([.localFile(name: "beds.txt", data: Data("beds".utf8), mimeType: "text/plain")]))
        rig.connection._sendAckTimeoutForTesting = .milliseconds(40)
        rig.connection._turnSendRetryDelayForTesting = .milliseconds(1)
        func turns() -> [String] {
            rig.prompts.reduce(into: []) { if case .prompt(_, _, _, _, _, let turn?) = $1, $0.last != turn { $0.append(turn) } }
        }
        rig.chat.sendPrompt()
        #expect(await eventually { rig.errors.count == 1 && !draft.isSubmissionInFlight && draft.pendingAttachments.count == 1 })
        #expect(rig.uploads == 1)

        rig.onPrompt = { requestId, _ in
            rig.send(.commandResult(command: "prompt", requestId: requestId, success: false, data: nil, error: "Not now.", code: nil))
        }
        rig.chat.sendPrompt()
        #expect(await eventually { rig.errors.count == 2 && !draft.isSubmissionInFlight })
        #expect(rig.uploads == 1 && turns().count == 1, "the server can tell that it is the same message")

        // Refused, the server may have used the upload up.
        rig.onPrompt = { requestId, turn in
            rig.send(.turnAck(command: "prompt", clientTurnId: turn, stage: .dispatched, requestId: requestId, duplicate: false))
        }
        rig.chat.sendPrompt()
        #expect(await eventually { draft.text.isEmpty && draft.pendingAttachments.isEmpty })
        #expect(rig.uploads == 2 && turns().count == 2)
    }

    /// The first message may have used its upload up.
    @Test func aMessageThatWasChangedUploadsItsFileAnew() async throws {
        let rig = try await ChatRig(draft: "Look at this.")
        defer { rig.close() }
        rig.connect()
        let draft = rig.chat.composerDraftController
        #expect(await eventually { rig.chat.composerDraftKey != nil && draft.text == "Look at this." })
        #expect(draft.setPendingAttachments([.localFile(name: "beds.txt", data: Data("beds".utf8), mimeType: "text/plain")]))
        await rig.send(answer: false)
        draft.text = "Look at that."
        #expect(draft.pendingAttachments.count == 1)
        await rig.send(answer: true)
        #expect(rig.uploads == 2 && Set(rig.turns).count == 2)
    }

    /// Its id is that draft's: a server that has a turn takes no second message under its id, and says nothing.
    @Test func aTurnNobodyConfirmedBelongsToTheDraftThatCameBack() async throws {
        let rig = try await ChatRig(draft: "Continue")
        defer { rig.close() }
        rig.connect()
        #expect(await eventually { rig.chat.composerDraftController.text == "Continue" })
        await rig.send(answer: false)
        await rig.send(answer: false)
        let first = try #require(rig.turns.last)
        #expect(Set(rig.turns) == [first], "untouched, it is the same message")
        try await rig.reopen()
        #expect(rig.chat.composerDraftController.text == "Continue")
        await rig.send(answer: false)
        #expect(Set(rig.turns) == [first], "also after the chat was left")

        // He saw that it got there, and deleted it. Later he says the same once more.
        rig.chat.composerDraftController.text = ""
        rig.chat.composerDraftController.text = "Continue"
        await rig.send(answer: false)
        let second = try #require(rig.turns.last)
        #expect(second != first)

        // Another one got there in between.
        rig.chat.composerDraftController.text = "Stop there"
        await rig.send(answer: true)
        #expect(rig.chat.composerDraftController.text.isEmpty)
        rig.chat.composerDraftController.text = "Continue"
        await rig.send(answer: true)
        #expect(Set(rig.turns).count == 4 && ![first, second].contains(rig.turns.last))
    }

    /// Taken out of the queue there, and sent again from the draft that came back.
    @Test func aDraftWhoseMessageWasRemovedFromTheQueueIsANewOne() async throws {
        let rig = try await ChatRig(draft: "Continue")
        defer { rig.close() }
        rig.connection.serverCapabilities?.sessionCommands = .init(version: 1, commands: ["prompt", "stop", "remove_queued_message"])
        rig.connect()
        #expect(await eventually { rig.chat.composerDraftController.text == "Continue" })
        await rig.send(answer: false)
        let remove = try #require(rig.chat.messageQueueSurfaceConfiguration.onRemove)
        try await remove("7")
        await rig.send(answer: true)
        #expect(Set(rig.turns).count == 2)
    }

    @Test func aDraftWhoseMessageWasStoppedIsANewOne() async throws {
        let rig = try await ChatRig(draft: "Continue")
        defer { rig.close() }
        rig.connect()
        #expect(await eventually { rig.chat.composerDraftController.text == "Continue" })
        await rig.send(answer: false)
        var stops = 0
        rig.chat.actionHandler._sendStopForTesting = { _ in stops += 1 }
        rig.chat.stopTurn()
        #expect(await eventually { stops == 1 })
        await rig.send(answer: true)
        #expect(Set(rig.turns).count == 2)
    }

    @Test func aConfirmedMessageMakesTheDraftThatWaitsANewOne() {
        let draft = ChatComposerDraftController(initialText: "Continue")
        func fail() -> UnconfirmedTurn? {
            guard let submission = draft.beginSubmission(draftClearance: .afterSuccess) else { return nil }
            draft.failSubmission(submission)
            draft.keep(UnconfirmedTurn(clientTurnId: "t", behavior: nil, message: "Continue", attachments: nil, context: nil, after: 0), of: submission)
            return draft.unconfirmedTurn
        }
        #expect(fail()?.clientTurnId == "t")
        draft.setAsideMessage()
        draft.restoreSetAsideMessage()
        #expect(draft.unconfirmedTurn?.clientTurnId == "t", "a call held the field, and the draft is as it was")
        draft.forgetUnconfirmedTurn()
        #expect(draft.unconfirmedTurn == nil && draft.text == "Continue")
        #expect(fail() != nil)
        draft.setAsideMessage()
        draft.forgetUnconfirmedTurn()
        draft.restoreSetAsideMessage()
        #expect(draft.unconfirmedTurn == nil && draft.text == "Continue")
    }

    @Test func aMessageThatGotThereAfterAllIsOneRowWhenItIsSentAgain() async throws {
        let rig = try await ChatRig(draft: "Continue")
        defer { rig.close() }
        rig.connect()
        #expect(await eventually { rig.chat.composerDraftController.text == "Continue" })
        rig.commit(Self.message(1401, text: "Continue", things: []))
        #expect(await eventually { rig.userRows.count == 1 }, "an older one with the same words")
        await rig.send(answer: false)
        rig.commit(Self.message(1401, text: "Continue", things: []), Self.message(1402, text: "Continue", things: []))
        #expect(await eventually { rig.userRows.count == 2 })
        await rig.send(answer: true)
        #expect(rig.chat.composerDraftController.text.isEmpty && Set(rig.turns).count == 1)
        #expect(rig.userRows.count == 2)

        // This one never got there: the row waits for it.
        rig.chat.composerDraftController.text = "Go on"
        await rig.send(answer: false)
        await rig.send(answer: true)
        #expect(rig.userRows.map(\.text) == ["Continue", "Continue", "Go on"])
    }

    /// A name that ends the sentence stays in it, on the row that waits for the server's as well.
    @Test func aMessageWhoseWordsNeedTheNameIsOneRow() async throws {
        let rig = try await ChatRig(draft: "Where do we put ")
        defer { rig.close() }
        rig.root.navigation.panes.hand(Self.plan, to: rig.sessionId)
        rig.connect()
        #expect(await eventually { !rig.chat.composerDraftController.repoPointers.isEmpty })
        rig.onPrompt = { requestId, turn in
            rig.send(.turnAck(command: "prompt", clientTurnId: turn, stage: .dispatched, requestId: requestId, duplicate: false))
        }
        rig.chat.sendPrompt()
        #expect(await eventually { rig.userRows.map(\.text) == ["Where do we put @Garden plan"] })
        rig.commit(Self.message(1301, text: "Where do we put @Garden plan", things: [Self.block(Self.plan, still: "s")]))
        #expect(await eventually { rig.userRows.first?.things.first?.still == "s" })
        #expect(rig.userRows.map(\.text) == ["Where do we put @Garden plan"])
    }

    @Test func aQueuedMessageKeepsTheThingsItWasSentWith() throws {
        let store = MessageQueueStore()
        store.applyConversationQueue(.empty, for: "s")
        let sent = store.enqueueOptimisticItem(
            for: "s", kind: .steer, message: "Look", attachments: nil, context: [PromptContextItem(thing: Self.plan)], id: "turn"
        )
        let others = MessageQueueItem(id: "6", message: "Look @Route", createdAt: 0)
        let queued = MessageQueueItem(id: "7", message: "Look @Garden plan", carried: false, createdAt: 0)
        store.applyConversationQueue(MessageQueueState(version: 0, steering: [others, queued], followUp: []), for: "s")
        store.optimisticItemDelivered(sent.id, kind: .steer, message: "Look", for: "s")
        #expect(store.queue(for: "s").steering.map(\.id) == ["6", "7"], "not beside its own copy")
        #expect(store.queue(for: "s").steering.map(\.things) == [[], [Self.plan]])
        store.applyConversationQueue(MessageQueueState(version: 0, steering: [queued], followUp: []), for: "s")
        #expect(store.queue(for: "s").steering.map(\.things) == [[Self.plan]])
    }

    @Test func aServerThatTakesNoThingsIsSentNone() async throws {
        let rig = try await ChatRig(offers: false)
        defer { rig.close() }
        #expect(rig.connection.promptContextSendRefusal([PromptContextItem(thing: Self.plan)]) != nil)
        rig.connection.serverCapabilities?.chatOffers = .init(version: 1)
        #expect(rig.connection.promptContextSendRefusal([PromptContextItem(thing: Self.plan)]) == nil)
    }

    // MARK: The card

    @Test func aMessagesThingsAreCardsAndTheirNamesLeaveOnlyItsEnd() throws {
        let (plan, route) = (Self.block(Self.plan, still: "s"), Self.block(Self.route))
        func shown(_ text: String, _ things: [JSONValue]) throws -> TraceEvent {
            try #require(ConversationTraceProjector.traceEvents(from: [Self.message(9, text: text, things: things)]).first)
        }
        #expect(try shown("Where do they go? @Garden plan", [plan]).text == "Where do they go?")
        #expect(try shown("Both. @Garden plan @Route", [plan, route]).text == "Both.")
        #expect(try shown("Where do we put @Garden plan", [plan]).text == "Where do we put @Garden plan", "the sentence needs it")
        #expect(try shown("Look at both @Garden plan @Route", [plan, route]).text == "Look at both @Garden plan @Route")
        #expect(try shown("@Garden plan", [plan]).text == "", "a thing alone is a message")
        #expect(try shown("Does @Garden plan fit?", [plan]).text == "Does @Garden plan fit?")
        #expect(try shown("Compare @Garden plan and @Route", [plan, route]).text == "Compare @Garden plan and @Route")
        #expect(try shown("Look. @Garden plan\n\nAttached files:\n- a.txt: a.txt", [plan]).text == "Look.\n\nAttached files:\n- a.txt: a.txt")
        var card = Self.plan
        card.still = "s"
        #expect(try shown("Both @Garden plan @Route", [plan, route]).context?.compactMap(\.thing) == [card, Self.route])

        let sent = Data(#"{"id":4,"kind":"pi.canvas.sent","inputCard":true,"card":{"kind":"custom","title":"Meadow","status":"Ann","body":"Look here","at":0,"thing":{"title":"Meadow","symbol":"leaf","type":"Board","link":"\#(Self.link("meadow"))"}}}"#.utf8)
        let event = try #require(ConversationTraceProjector.traceEvents(from: [try JSONDecoder().decode(ConversationEntryView.self, from: sent)]).first)
        #expect(event.presentation?.thing?.title == "Meadow")
        #expect(event.text == "Ann\n\nLook here", "its name is on the thing's own card alone, which knows its lock")
    }

    /// Words with an `@` are the mention's; the same ones without it somebody typed.
    @Test func aMentionGivesWayToAnotherWordAndTypedWordsStay() {
        let garden = ThingCard(title: "Garden", symbol: "leaf", type: "Board", link: Self.link("garden"))
        func hiding(_ hidden: Set<String>, in text: String) -> String {
            ThingMentions.hiding(hidden, of: [garden, Self.plan], in: text, as: "Item")
        }
        #expect(hiding(["Garden plan"], in: "Does @Garden plan fit the Garden plan of @Garden?") == "Does @Item fit the Garden plan of @Garden?")
        #expect(hiding(["Garden"], in: "@Garden plan, @Garden, a@b @") == "@Garden plan, @Item, a@b @")
        #expect(hiding([], in: "@Garden") == "@Garden")
    }

    @Test(arguments: ["message", "card", "queue", "outline"])
    func aThingBehindItsLockIsNamedNowhereInTheChat(place: String) async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        let locks = ScopedLockService.shared
        defer { locks.forgetServer(Self.server) }
        ThingHomes.shared.learn(.init(session: nil, workspace: "p-named"), id: "named", on: Self.server)
        let thing = ThingCard(title: "Garden plan", symbol: "leaf", type: "Board", link: Self.link("named"))
        let context = [PromptContextItem(thing: thing)]
        let row = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "Does @Garden plan fit?", images: [], context: context, canFork: false, onFork: nil
        ))
        let card = CustomTimelineRowContentView(configuration: CustomTimelineRowConfiguration(
            message: "", presentation: Self.sentCard(of: thing), isExpanded: false, bodyWidth: 300
        ))
        let queue = MessageQueueView(presentation: .drawer)
        queue.apply(MessageQueueSurfaceConfiguration(
            queue: MessageQueueState(version: 1, steering: [MessageQueueItem(id: "q", message: "Is @Garden plan done?", context: context, createdAt: 0)], followUp: []),
            onRemove: nil, onEditInComposer: nil
        ), themeID: .light)
        let items: [ChatItem] = [
            .userMessage(id: "1", text: "Does @Garden plan fit?", timestamp: Date(), context: context),
            .customEvent(id: "2", message: "", presentation: Self.sentCard(of: thing)),
        ]
        let outline = SessionOutlineViewController(items: items, toolArgsStore: ToolArgsStore(), onSelect: { _ in }, onClose: {})
        let host = UIViewController()
        rig.present(host)
        host.addChild(outline)
        outline.view.frame = CGRect(x: 0, y: 300, width: 390, height: 400)
        for view in [row, card, queue, outline.view!] as [UIView] { host.view.addSubview(view) }
        for (view, y) in [(row, 0.0), (card, 100), (queue, 200)] as [(UIView, CGFloat)] { view.frame = CGRect(x: 0, y: y, width: 390, height: 100) }
        func said(_ view: UIView) -> String { Self.words(in: view).joined(separator: "\n") }
        let view = ["message": row, "card": card, "queue": queue, "outline": outline.view!][place]! as UIView
        #expect(await eventually { said(view).contains("Garden plan") })

        locks.lock(.workspace(serverId: Self.server, workspaceId: "p-named"))
        #expect(await eventually { !said(view).contains("Garden plan") && said(view).contains("Item") })
        let words = ["message": "Does @Item fit?", "card": "Locked", "queue": "Is @Item done?", "outline": "Does @Item fit?"]
        #expect(said(view).contains(words[place]!))
        #expect(PromptContextItem.chatMessageTitle(ThingMentions.shown("Does @Garden plan fit?", with: context)) == "Does @Item fit?")
        let entries = SessionOutlineIndex.entries(items: items, toolArgsStore: ToolArgsStore(), toolDetails: { _ in nil })
        #expect(SessionOutlineIndex.filtered(entries, filter: .all, query: "Garden").isEmpty)

        locks.forgetServer(Self.server)
        #expect(await eventually { said(view).contains("Garden plan") })
    }

    /// Beside a thing's card, and as well when the thing's name gives way under its lock.
    @Test func aPathInAMessageOpensFromItsChat() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        let locks = ScopedLockService.shared
        defer { locks.forgetServer(Self.server) }
        ThingHomes.shared.learn(.init(session: nil, workspace: "p-path"), id: "path", on: Self.server)
        let thing = ThingCard(title: "Garden plan", symbol: "leaf", type: "Board", link: Self.link("path"))
        let row = UserTimelineRowContentView(configuration: UserTimelineRowConfiguration(
            text: "Does `docs/beds.md` go with @Garden plan?", images: [], context: [PromptContextItem(thing: thing)],
            canFork: false, onFork: nil, origin: .init(serverID: Self.server, workspaceID: "p-1", sessionID: "s-1")
        ))
        let host = UIViewController()
        rig.present(host)
        host.view.addSubview(row)
        row.frame = CGRect(x: 0, y: 0, width: 390, height: 200)
        func path() -> ResourceReference? {
            let text = Self.views(UITextView.self, in: row).compactMap(\.attributedText).first { $0.string.contains("beds.md") }
            var url: URL?
            text?.enumerateAttribute(.link, in: NSRange(location: 0, length: text?.length ?? 0)) { value, _, _ in url = url ?? value as? URL }
            guard let url, case .resourceReference(let reference)? = row.textLinkDelegate.classifyLink(url) else { return nil }
            return reference
        }
        #expect(await eventually { Self.labels(in: row).contains("Garden plan") })
        #expect(path()?.fileCandidatePath == "docs/beds.md" && path()?.sourceSessionID == "s-1")
        locks.lock(.workspace(serverId: Self.server, workspaceId: "p-path"))
        #expect(await eventually { Self.words(in: row).contains { $0.contains("go with @Item?") } })
        #expect(path()?.fileCandidatePath == "docs/beds.md" && path()?.sourceSessionID == "s-1")
    }

    /// The id names a picture in its own chat's store alone.
    @Test func aCardShowsItsOwnChatsPicture() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        let host = UIViewController()
        rig.present(host)
        var fetched: [String] = []
        let still = "image-1-0-2-\(UUID().uuidString)"
        func show(_ session: String, server: String = Self.server, width: CGFloat) async -> CGFloat? {
            let card = ThingCard(title: "Route", symbol: "leaf", type: "Board", link: Self.link("route", server: server), still: still)
            let picture = UIGraphicsImageRenderer(size: CGSize(width: width, height: 20)).image { $0.fill(CGRect(x: 0, y: 0, width: width, height: 20)) }.pngData()!
            let view = ThingCardView(card: card, identifier: nil, textColor: .label, palette: ThemeID.light.palette, sessionId: session, fetchStill: { _ in
                fetched.append("\(server) \(session)")
                return picture
            })
            host.view.addSubview(view)
            func shown() -> UIImage? { Self.views(UIImageView.self, in: view).first { $0.contentMode == .scaleAspectFit }?.image }
            #expect(await eventually { shown() != nil })
            return shown().map { $0.size.width / $0.size.height * 20 }
        }
        #expect(await show("s-a", width: 40) == 40)
        #expect(await show("s-b", width: 80) == 80)
        #expect(await show("s-a", server: "sha256:other", width: 60) == 60)
        #expect(await show("s-a", width: 100) == 40, "kept for its own")
        #expect(fetched == ["\(Self.server) s-a", "\(Self.server) s-b", "sha256:other s-a"])
    }

    @Test func aCardOpensItsLinkAndSaysNothingBehindTheLockWhereItLives() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        let locks = ScopedLockService.shared
        defer { locks.forgetServer(Self.server) }
        var card = Self.plan
        card.still = "still-\(UUID().uuidString)"
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 40, height: 20)) }
        rig.answers["GET things/plan"] = (200, #"{"id":"plan","type":"Board","home":{"session":null,"workspace":"p-9"}}"#)
        // Something else there has a lock: where this one lives isn't known yet.
        locks.lock(.workspace(serverId: Self.server, workspaceId: "p-8"))
        let view = ThingCardView(card: card, identifier: "card", textColor: .label, palette: ThemeID.light.palette, fetchStill: { _ in picture })
        let host = UIViewController()
        rig.present(host)
        host.view.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 300, height: 220)
        #expect(Self.labels(in: view) == ["Item", "Locked"])

        #expect(await eventually { Self.labels(in: view) == ["Garden plan", "Board"] }, "its home is asked for, and has no lock")
        #expect(await eventually { Self.pictures(in: view).contains { $0.size.width >= 40 } })
        #expect(view.accessibilityLabel == "Garden plan, Board")

        locks.lock(.workspace(serverId: Self.server, workspaceId: "p-9"))
        #expect(await eventually { Self.labels(in: view) == ["Item", "Locked"] })
        #expect(!Self.pictures(in: view).contains { $0.size.width >= 40 })
        #expect(view.accessibilityLabel == "Item, Locked")

        #expect(view.accessibilityActivate())
        #expect(rig.opened.requests == [.thing(ThingOpen(serverId: Self.server, sourceServerID: nil, thingId: "plan"))])
    }

    /// Its server no longer says where it was, which may be the place that is locked.
    @Test func aCardOfAThingThatIsGoneSaysNothingWhileAnythingThereIsLocked() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        let locks = ScopedLockService.shared
        defer { locks.forgetServer(Self.server) }
        locks.lock(.workspace(serverId: Self.server, workspaceId: "p-8"))
        let host = UIViewController()
        rig.present(host)
        func card(_ id: String) -> ThingCardView {
            let card = ThingCard(title: "Route", symbol: "leaf", type: "Board", link: Self.link(id))
            let view = ThingCardView(card: card, identifier: nil, textColor: .label, palette: ThemeID.light.palette, fetchStill: nil)
            host.view.addSubview(view)
            return view
        }
        let gone = card("gone")
        #expect(await rig.root.coordinator.lookupThing("gone", on: Self.server) == .notFound)
        #expect(await eventually { rig.lookups == 2 }, "the card's own, and this one")
        for _ in 0..<3 {
            _ = card("gone")
            gone.setNeedsUpdateProperties()
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(rig.lookups == 2, "its server has said so")
        rig.connection.handleAppEvent(.connected(serverTime: 0, snapshotRequired: false))
        #expect(await eventually { rig.lookups > 2 })
        #expect(Self.labels(in: gone) == ["Item", "Locked"])
        locks.forgetServer(Self.server)
        #expect(await eventually { Self.labels(in: gone) == ["Route", "Board"] })
    }

    /// At launch a chat shows before its server can be asked for files.
    @Test func aPictureDrawnAsItsWordsLoadsOnceTheServerCanBeAsked() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        let client = rig.connection.apiClient
        rig.connection.setAPIClientForTesting(nil)
        rig.connect()
        rig.commit(Wire.assistant(1501, [["type": "text", "text": "Here it is.\n\n![The garden](garden.png)"]]))
        #expect(await eventually { Self.words(in: rig.chat.view).contains { $0.contains("[The garden]") } })
        rig.connection.setAPIClientForTesting(client)
        #expect(await eventually { !Self.views(NativeMarkdownImageView.self, in: rig.chat.view).isEmpty })
    }

    private static func message(_ id: Int, text: String, things: [JSONValue]) -> ConversationEntryView {
        ConversationEntryView(id: id, kind: "pi.user", model: [.object([
            "role": .string("user"), "timestamp": .number(0),
            "content": .array([.object(["type": .string("text"), "text": .string(text)])] + things),
        ])])
    }

    private static func block(_ card: ThingCard, still: String? = nil) -> JSONValue {
        var fields: [String: JSONValue] = [
            "title": .string(card.title), "symbol": .string(card.symbol), "type": .string(card.type), "link": .string(card.link),
        ]
        fields["still"] = still.map(JSONValue.string)
        return .object(["type": .string("thing"), "thing": .object(fields)])
    }

    private static func labels(in view: UIView) -> [String] {
        guard !view.isHidden else { return [] }
        return ((view as? UILabel)?.text.map { [$0] } ?? []) + view.subviews.flatMap(labels)
    }

    private static func sentCard(of thing: ThingCard) -> TraceEventPresentation {
        TraceEventPresentation(kind: "custom", title: thing.title, subtitle: nil, status: nil, body: nil, fields: nil, accent: nil, thing: thing)
    }

    private static func views<V: UIView>(_ kind: V.Type, in view: UIView) -> [V] {
        ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(kind, in: $0) }
    }

    private static func words(in view: UIView) -> [String] {
        let own = (view as? UILabel)?.text ?? (view as? UITextView)?.text
        return [own, view.accessibilityLabel].compactMap(\.self) + view.subviews.flatMap(words)
    }

    private static func pictures(in view: UIView) -> [UIImage] {
        ((view as? UIImageView)?.image.map { [$0] } ?? []) + view.subviews.flatMap(pictures)
    }

    fileprivate static func find(_ id: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == id { return view }
        return view.subviews.lazy.compactMap { find(id, in: $0) }.first
    }
}

/// A chat on screen, on a server that answers from `answers` ("GET offers" is this chat's).
@MainActor
final class ChatRig {
    let root: AppRootEnvironment
    let connection: ServerConnection
    private(set) var chat: ChatViewController
    let sessionId = "s-\(UUID().uuidString)"
    let opened = TestOpenRequestRecorder()
    var onPrompt: (_ requestId: String, _ turn: String) -> Void = { _, _ in }
    private(set) var prompts: [ClientMessage] = []
    private let window = makeSceneWindow()
    private let scope: TestURLProtocol.RouteScope
    private let state = OSAllocatedUnfairLock(initialState: (answers: [String: (Int, String)](), asked: [String](), uploads: 0, lookups: 0))

    var answers: [String: (Int, String)] {
        get { state.withLock { $0.answers } }
        set { state.withLock { $0.answers = newValue } }
    }
    /// What was asked about offers.
    var asked: [String] { state.withLock { $0.asked } }
    /// How many files were uploaded.
    var uploads: Int { state.withLock { $0.uploads } }
    /// How often a thing was looked up.
    var lookups: Int { state.withLock { $0.lookups } }
    /// The turn of each prompt that was sent.
    var turns: [String] { prompts.compactMap { if case .prompt(_, _, _, _, _, let turn) = $0 { turn } else { nil } } }
    var plus: [String] { chat.composer.bar.attachButton.menu?.children.map(\.title) ?? [] }
    var errors: [String] { chat.reducer.items.compactMap { if case .error(_, let words) = $0 { words } else { nil } } }
    var userRows: [(text: String, things: [ThingCard])] {
        chat.reducer.items.compactMap { if case .userMessage(_, let text, _, _, let context) = $0 { (text, context.compactMap(\.thing)) } else { nil } }
    }

    var alert: UIAlertController? { Router.topPresenter(from: chat) as? UIAlertController }

    init(offers: Bool = true, draft: String = "") async throws {
        let sessionId = sessionId
        scope = TestURLProtocol.routeScope { [state] request in
            let path = (request.url?.path ?? "").replacingOccurrences(of: "/sessions/\(sessionId)/", with: "").trimmingPrefix("/")
            let key = "\(request.httpMethod ?? "GET") \(path)"
            let answer = state.withLock { state -> (Int, String)? in
                if key.contains("offers") { state.asked.append(key) }
                if key.hasPrefix("GET things/") { state.lookups += 1 }
                if key.hasSuffix("attachments") {
                    state.uploads += 1
                    return (201, #"{"uploadId":"up-\#(state.uploads)","contentUrl":"/content","maxFileBytes":1024,"expiresAt":999999}"#)
                }
                if key.hasSuffix("/content") {
                    return (200, #"{"attachment":{"type":"attachment","id":"up-\#(state.uploads)","source":"upload","name":"beds.txt","mimeType":"text/plain","sizeBytes":4,"kind":"text"}}"#)
                }
                return state.answers[key]
            }
            return try mockJSONResponse(status: answer?.0 ?? 404, json: answer?.1 ?? "{}", for: request)
        }
        root = try await makeTestAppRoot(readyServerId: "sha256:orchard", apiClient: makeTestURLProtocolClient())
        connection = try #require(root.windowConnection)
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.things = .init(version: 1, origins: [])
        if offers { connection.serverCapabilities?.chatOffers = .init(version: 1) }
        connection._connectStreamForTesting = { [weak connection] in
            connection?.wsClient?._setStatusForTesting(.connected)
            return AsyncStream { _ in }
        }
        connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "p-1"))
        root.opener._openRequestObserverForTesting = { [opened] in opened.record($0) }
        if !draft.isEmpty {
            root.composerDraftStore.keepUnsentMessage(draft, serverID: "sha256:orchard", workspaceID: "p-1", sessionID: sessionId)
        }
        chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: root.navigation, historyPort: FakeChatSessionHistory())
        connection._sendMessageForTesting = { [weak self] message in
            if case .removeQueuedMessage(_, let request?) = message {
                _ = self?.connection.commands.resolveCommandResult(
                    command: message.typeLabel, requestId: request, success: true, data: [:], error: nil
                )
            }
            guard let self, case .prompt(_, _, _, _, let requestId?, let turn?) = message else { return }
            prompts.append(message)
            onPrompt(requestId, turn)
        }
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = UINavigationController(rootViewController: chat)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { self.chat.sessionManager.ownsFocusClaim })
    }

    func present(_ controller: UIViewController) {
        window.rootViewController = controller
        window.layoutIfNeeded()
    }

    func tap(_ title: String) {
        (chat.composer.bar.attachButton.menu?.children.first { $0.title == title } as? UIAction)?.performWithSender(nil, target: nil)
    }

    /// The socket's first messages, some time after the chat is on screen.
    func connect() {
        var session = makeTestSession(id: sessionId, workspaceId: "p-1", status: .ready)
        session.engine = .durable
        send(.connected(session: session))
        send(.conversationStream(.snapshot(.init(conversationId: 7, head: 0, hasOlder: false, entries: [], docs: [:]))))
    }

    func commit(_ entries: ConversationEntryView...) {
        send(.conversationStream(.snapshot(.init(conversationId: 7, head: 0, hasOlder: false, entries: entries, docs: [:]))))
    }

    /// Sends the draft; the server takes it, or nobody hears whether it did.
    func send(answer: Bool) async {
        connection._sendAckTimeoutForTesting = answer ? .seconds(10) : .milliseconds(40)
        connection._turnSendRetryDelayForTesting = .milliseconds(1)
        onPrompt = { [weak self] requestId, turn in
            guard answer else { return }
            self?.send(.turnAck(command: "prompt", clientTurnId: turn, stage: .dispatched, requestId: requestId, duplicate: false))
        }
        let count = prompts.count
        chat.sendPrompt()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            self.prompts.count > count && !self.chat.composerDraftController.isSubmissionInFlight && !self.chat.actionHandler.isSending
        })
    }

    /// Leaves the chat and comes back to it.
    func reopen() async throws {
        window.rootViewController = UIViewController()
        window.layoutIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !self.chat.sessionManager.ownsFocusClaim })
        chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: root.navigation, historyPort: FakeChatSessionHistory())
        window.rootViewController = UINavigationController(rootViewController: chat)
        window.layoutIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { self.chat.sessionManager.ownsFocusClaim })
        // The new chat listens some time after it has the claim.
        for _ in 0..<50 where !chat.sessionManager.showsHostState {
            connect()
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(chat.sessionManager.showsHostState)
    }

    func send(_ message: ServerMessage) {
        connection.routeStreamMessage(StreamMessage(sessionId: sessionId, seq: nil, currentSeq: nil, message: message))
    }

    func close() {
        hideTestWindow(window)
        window.rootViewController = nil
        connection.disconnectStream()
        scope.end()
    }
}
