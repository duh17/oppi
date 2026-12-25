import Foundation
import Testing
import UIKit
@testable import Oppi

/// Cards, buttons by meaning and answers that can be taken back, drawn from `protocol/screens.json`'s own pages in a
/// window, over a scripted socket: an answer leaves once, when its time is over, its page is left or the app goes to
/// the background, and a refusal stands on its card.
@MainActor
@Suite("Plugin screen cards", .serialized)
struct PluginScreenCardsTests {
    private static let entry = "test.entry"

    private struct Fixture: Decodable { let pages: [String: JSONValue] }

    static func page(_ name: String) throws -> JSONValue {
        try #require(try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("screens.json")).pages[name])
    }

    /// The page in a window, its watch open on a scripted socket.
    @MainActor
    final class Screen {
        let page: PluginScreenViewController
        let window: UIWindow
        let factory = ScriptedScreenSocketFactory(pings: [])
        var socket: ScriptedScreenSocket { factory.sockets[factory.sockets.count - 1] }

        init(
            undoTime: Duration, scope: String = "server", root: AppRootEnvironment? = nil, aiSharing: AISharingGate = AISharingGate(serverId: "sha256:cards")
        ) throws {
            let factory = factory
            page = PluginScreenViewController(entry: PluginScreenCardsTests.entry, scope: scope, page: "list", title: "", root: root ?? makeTestAppRoot())
            page.undoTime = undoTime
            let endpoint = PluginScreenStream.Endpoint(
                url: URL(string: "wss://127.0.0.1:7749/screens/stream")!, token: { "test-token" }, renewer: nil,
                tlsCertFingerprint: nil, tlsServerName: nil, tunnelRoute: .direct
            )
            page.stream = PluginScreenStream(
                endpoint: { endpoint },
                aiSharing: { aiSharing },
                timing: .init(pingInterval: .seconds(60), pingTimeout: .milliseconds(100), actDeadline: .seconds(60), backoff: [.milliseconds(10)]),
                webSocketFactory: factory.makeTransport
            )
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 1400)
            window.rootViewController = UINavigationController(rootViewController: page)
            window.makeKeyAndVisible()
        }

        func draw(_ value: JSONValue) async throws {
            _ = try await factory.socket(0)
            let isWatched = await waitForMainActorCondition { [self] in page.watchId != nil && !socket.watched.isEmpty }
            #expect(isWatched)
            try sendValue(value)
            // This page's rows: the loading row is a cell too.
            guard case .object(let sent) = value, case .array(let sections)? = sent["sections"] else { throw CocoaError(.coderReadCorrupt) }
            let ids: [String] = sections.compactMap { section in
                guard case .object(let fields) = section, case .string(let id)? = fields["id"] else { return nil }
                return id
            }
            let hasRows = await shows { [self] in
                page.content?.sections.map(\.id) == ids && !page.shownItems.isEmpty && !page.collectionView.visibleCells.isEmpty
            }
            #expect(hasRows)
        }

        /// The server's page on the newest socket, as the stream hears it.
        func sendValue(_ value: JSONValue) throws {
            let watch = try #require(socket.sent.lazy.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                .last { $0["type"] as? String == "watch" }?["watch"] as? String)
            let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            socket.yield(#"{"type":"value","watch":"\#(watch)","value":\#(json)}"#)
        }

        var alert: UIAlertController? { window.rootViewController?.presentedViewController as? UIAlertController }

        func shows(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(3)) { [self] in
                layout()
                return condition()
            }
        }

        func layout() {
            page.setNeedsUpdateProperties()
            page.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            page.collectionView.layoutIfNeeded()
        }

        func button(_ section: String, _ row: String, _ more: String = "") -> UIButton? {
            let id = "screen.\(PluginScreenCardsTests.entry).list.\(section).\(row)\(more)"
            return page.view.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == id && $0.window != nil && !$0.isHiddenInTree }
        }

        func tap(_ section: String, _ row: String, _ more: String = "") throws {
            try #require(button(section, row, more), "no \(section).\(row)\(more)").sendActions(for: .primaryActionTriggered)
            layout()
        }

        /// The acts that left for the server, over every socket.
        var acts: [[String: Any]] {
            factory.sockets.flatMap(\.sent).compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                .filter { $0["type"] as? String == "act" }
        }
        var actedRows: [String] { acts.compactMap { $0["row"] as? String } }

        func answer(ok: Bool, message: String? = nil) throws {
            let call = try #require(acts.last?["call"] as? String)
            let words = message.map { #","message":"\#($0)""# } ?? ""
            socket.yield(#"{"type":"result","call":"\#(call)","ok":\#(ok)\#(words)}"#)
        }
    }

    // MARK: Undo

    @Test("an answer stands with Undo in its card for its time, then leaves once")
    func anAnswerLeavesWhenItsTimeIsOver() async throws {
        let screen = try Screen(undoTime: .milliseconds(400))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        try screen.tap("links", "links.again")
        #expect(screen.acts.isEmpty, "Nothing has left yet")
        #expect(await screen.shows { screen.button("links", "links.again", ".undo") != nil })
        #expect(screen.button("links", "links.again") == nil && screen.button("links", "links.leave") == nil, "Undo stands in their place")
        #expect(screen.button("water", "water.yes") != nil, "Another card keeps its own")
        #expect(await screen.shows { screen.actedRows == ["links.again"] })
        #expect(await screen.shows { screen.button("links", "links.again", ".undo") == nil }, "It has left")
        #expect(screen.button("links", "links.again") == nil, "No second answer while the server has the first")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(600)) { screen.actedRows.count == 1 })
    }

    @Test("Undo takes an answer back: nothing leaves, and its buttons are there again")
    func undoTakesItBack() async throws {
        let screen = try Screen(undoTime: .milliseconds(400))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        try screen.tap("water", "water.no")
        #expect(await screen.shows { screen.button("water", "water.no", ".undo") != nil })
        try screen.tap("water", "water.no", ".undo")
        #expect(await screen.shows { screen.button("water", "water.no") != nil })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(700)) { screen.acts.isEmpty })
    }

    @Test("an answer Undo follows asks nothing first; one that leaves at once still asks")
    func undoIsAskedNoQuestion() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        let confirm = #""role":"destructive","confirm":{"title":"Really?","button":"Do it"}"#
        try await screen.draw(try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"title":"Asks","sections":[
          {"id":"held","card":true,"rows":[{"kind":"item","id":"a","title":"Sow?"},{"kind":"button","id":"decline","title":"Decline","action":"decline","undo":true,\#(confirm)}]},
          {"id":"now","card":true,"rows":[{"kind":"item","id":"b","title":"Beds"},{"kind":"button","id":"clear","title":"Clear","action":"clear",\#(confirm)}]}]}
        """#.utf8)))
        try screen.tap("held", "decline")
        #expect(await screen.shows { screen.button("held", "decline", ".undo") != nil })
        #expect(screen.alert == nil)
        try screen.tap("now", "clear")
        #expect(await screen.shows { screen.alert?.title == "Really?" })
        #expect(screen.acts.isEmpty && screen.button("now", "clear", ".undo") == nil)
        screen.alert?.dismiss(animated: false)
    }

    /// An act with both `confirm` and `undo` never goes with neither a question nor an Undo to be seen.
    @Test("a tile, which has no place for Undo, still asks; the same item as a row shows Undo", arguments: ["tiles", "rows"], ["menu", "actions"])
    func aTileStillAsks(layout: String, from: String) async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        let layoutField = layout == "tiles" ? #""layout":"tiles","# : ""
        try await screen.draw(try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"title":"Beds","sections":[{"id":"beds",\#(layoutField)"rows":[{"kind":"item","id":"north","title":"North",
          "\#(from)":[{"id":"clear","title":"Clear","undo":true,"role":"destructive","confirm":{"title":"Really?","button":"Do it"}}]}]}]}
        """#.utf8)))
        let row = try #require(screen.page.content?.sections.first?.rows.first)
        #expect((screen.page.tileDrawing(of: "north") != nil) == (layout == "tiles"))
        let act = try #require(screen.page.itemAccessibilityActions(row, section: "beds").first { $0.name == "Clear" })
        #expect(act.actionHandler?(act) == true)
        if layout == "tiles" {
            #expect(await screen.shows { screen.alert?.title == "Really?" })
            #expect(screen.page.held.isEmpty && screen.acts.isEmpty)
            screen.alert?.dismiss(animated: false)
        } else {
            #expect(await screen.shows { screen.button("beds", "north", ".undo") != nil })
            #expect(screen.alert == nil)
        }
        guard from == "menu" else { return }
        // The same by a long press.
        screen.page.held = [:]
        #expect(await screen.shows { screen.alert == nil })
        let menu = try #require(screen.page.itemContextMenu(for: "north"))
        let element = try #require(menu.children.compactMap { $0 as? UIAction }.first { $0.title == "Clear" })
        element.performWithSender(nil, target: nil)
        #expect(await screen.shows { layout == "tiles" ? screen.alert?.title == "Really?" : screen.button("beds", "north", ".undo") != nil })
        #expect(screen.acts.isEmpty)
        screen.alert?.dismiss(animated: false)
    }

    @Test("an answer of a floating button that stands in a card shows its Undo in the foot, one by a swipe in the card")
    func aCardsFloatingButtonShowsUndo() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        let decline = #""title":"Decline","undo":true,"role":"destructive","confirm":{"title":"Really?","button":"Do it"}"#
        try await screen.draw(try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"title":"Asks","foot":["no"],"sections":[{"id":"ask","card":true,"rows":[
          {"kind":"item","id":"head","title":"Sow?","actions":[{"id":"decline",\#(decline)}]},{"kind":"button","id":"no","action":"decline",\#(decline)}]}]}
        """#.utf8)))
        try screen.tap("ask", "no")
        #expect(await screen.shows { screen.button("ask", "no", ".undo") != nil })
        let (undo, foot) = (try #require(screen.button("ask", "no", ".undo")), try #require(screen.page.foot))
        #expect(screen.alert == nil && undo.isDescendant(of: foot))
        try screen.tap("ask", "no", ".undo")
        #expect(await screen.shows { screen.button("ask", "no") != nil && screen.page.held.isEmpty })
        let head = try #require(screen.page.content?.sections.first?.head)
        let swipe = try #require(screen.page.itemAccessibilityActions(head, section: "ask").first { $0.name == "Decline" })
        #expect(swipe.actionHandler?(swipe) == true)
        #expect(await screen.shows { screen.button("ask", "head", ".undo") != nil })
        #expect(screen.alert == nil && screen.acts.isEmpty)
    }

    @Test("leaving the page sends what it holds, and its watch ends after that")
    func leavingSendsIt() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        try screen.tap("links", "links.leave")
        try screen.tap("water", "water.yes")
        screen.page.navigationController?.setViewControllers([UIViewController()], animated: false)
        #expect(await waitForMainActorCondition { screen.actedRows.sorted() == ["links.leave", "water.yes"] })
        func kinds() -> [String] {
            screen.socket.sent.compactMap { text in ["act", "unwatch"].first { text.contains("\"type\":\"\($0)\"") } }
        }
        #expect(kinds() == ["act", "act"], "Its watch stays until both are settled")
        for call in screen.acts.compactMap({ $0["call"] as? String }) { screen.socket.yield(#"{"type":"result","call":"\#(call)","ok":true}"#) }
        #expect(await waitForMainActorCondition { kinds().count == 3 })
        #expect(kinds() == ["act", "act", "unwatch"], "\(screen.socket.sent)")
    }

    @Test("the app going to the background sends what the page holds, once")
    func theBackgroundSendsIt() async throws {
        let screen = try Screen(undoTime: .milliseconds(500))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        try screen.tap("links", "links.again")
        // And back at once: the app's own phase follows this scene, and other tests read it.
        for name in [UIScene.didEnterBackgroundNotification, UIScene.willEnterForegroundNotification, UIScene.didActivateNotification] {
            NotificationCenter.default.post(name: name, object: screen.window.windowScene)
        }
        #expect(await waitForMainActorCondition { screen.actedRows == ["links.again"] })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(800)) { screen.actedRows.count == 1 })
    }

    @Test("an answer the server refuses says why on its card, which has its buttons again")
    func aRefusalStandsOnItsCard() async throws {
        let screen = try Screen(undoTime: .milliseconds(50))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        try screen.tap("links", "links.again")
        #expect(await screen.shows { screen.acts.count == 1 })
        try screen.answer(ok: false, message: "This is already answered.")
        #expect(await screen.shows { screen.page.failures["links"] == "This is already answered." && screen.button("links", "links.again") != nil })
        #expect(screen.acts.count == 1)
    }

    @Test("VoiceOver hears a card whole, and what is on its way in place of the buttons")
    func aCardIsSpoken() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        let head = try #require(screen.button("links", "links.words"))
        #expect(head.accessibilityLabel == "The schedule “Broken links” failed")
        #expect(head.accessibilityValue?.hasPrefix("Failed, Schedules, Website, The model's answer failed.") == true, "\(head.accessibilityValue ?? "")")
        try screen.tap("links", "links.words", ".detail")
        #expect(await screen.shows { screen.button("links", "links.words")?.accessibilityValue?.hasSuffix("Next run: Today at 6:30 AM") == true })
        try screen.tap("links", "links.again")
        #expect(await screen.shows { screen.button("links", "links.again", ".undo") != nil })
        let cell = try #require(screen.page.collectionView.visibleCells.first { $0.descendants(of: UIButton.self).contains { $0.accessibilityLabel == "Undo" } })
        #expect(cell.accessibilityElements?.compactMap { ($0 as? UILabel)?.text } == ["Sending “Run again” in a moment."])
    }

    @Test("an answer given while there is no socket goes out on the next one once the server has the page, also when it is left")
    func anAnswerWaitsForItsPage() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        try screen.tap("links", "links.again")
        screen.page.stream?.prepareForBackground()
        let stream = screen.page.stream
        screen.page.navigationController?.setViewControllers([UIViewController()], animated: false)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(150)) { screen.acts.isEmpty })
        stream?.resume()
        _ = try await screen.factory.socket(1)
        #expect(await waitForMainActorCondition { screen.socket.watched == ["list"] })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { screen.acts.isEmpty }, "The server has no page to find its row on")
        try screen.sendValue(try Self.page("cards"))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.actedRows == ["links.again"] })
        try screen.answer(ok: true)
        // Its page is gone: the watch it went out on ends after it.
        #expect(await waitForMainActorCondition { screen.socket.sent.last?.contains("unwatch") == true }, "\(screen.socket.sent)")
    }

    @Test("a refusal that comes after the page is left says so where the person is, with what was asked")
    func aRefusalAfterLeaving() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        try screen.tap("links", "links.again")
        screen.page.navigationController?.setViewControllers([UIViewController()], animated: false)
        #expect(await waitForMainActorCondition { screen.acts.count == 1 })
        #expect(await waitForMainActorCondition { screen.page.view.window == nil })
        try screen.answer(ok: false, message: "This is already answered.")
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.alert != nil })
        #expect(screen.alert?.title == "“Run again” Wasn’t Taken")
        #expect(screen.alert?.message == "The schedule “Broken links” failed\n\nThis is already answered.")
        screen.window.rootViewController?.dismiss(animated: false)
    }

    @Test("two refusals stand in one alert, each with what was asked, until it is dismissed")
    func twoRefusals() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        try screen.tap("links", "links.again")
        try screen.tap("water", "water.yes")
        screen.page.navigationController?.setViewControllers([UIViewController()], animated: false)
        #expect(await waitForMainActorCondition { screen.acts.count == 2 && screen.page.view.window == nil })
        for call in screen.acts.compactMap({ $0["call"] as? String }) {
            screen.socket.yield(#"{"type":"result","call":"\#(call)","ok":false,"message":"Too late."}"#)
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.alert?.title == "2 Answers Weren\u{2019}t Taken" })
        #expect(screen.alert?.message == """
            The schedule “Broken links” failed
            “Run again”: Too late.

            Water the seedlings tonight?
            “Yes, for 10 minutes”: Too late.
            """)
        screen.window.rootViewController?.dismiss(animated: false)
    }

    @Test("a refusal is told in the app's own window, not in what lies over it")
    func theWindowToTellIn() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let (cover, hidden, content) = (UIWindow(windowScene: scene), UIWindow(windowScene: scene), UIWindow(windowScene: scene))
        defer { for window in [cover, hidden, content] { hideTestWindow(window) } }
        cover.windowLevel = .alert + 1
        for window in [cover, content] { window.isHidden = false }
        #expect(PluginScreenRefusals.contentWindow(of: [cover, hidden, content]) === content)
    }

    // MARK: Who gets an answer

    /// An answer that has left, and the server's refusal until this device allows who gets it.
    private func asked(_ question: ScriptedSharingQuestion, isLeft: Bool) async throws -> Screen {
        let screen = try Screen(undoTime: .seconds(60), aiSharing: question.gate)
        try await screen.draw(try Self.page("cards"))
        try screen.tap("links", "links.again")
        if isLeft {
            screen.page.navigationController?.setViewControllers([UIViewController()], animated: false)
        } else {
            screen.page.sendHeldAnswers()
        }
        #expect(await waitForMainActorCondition { screen.acts.count == 1 && (screen.page.view.window == nil) == isLeft })
        let call = try #require(screen.acts.first?["call"] as? String)
        screen.socket.yield(#"{"type":"result","call":"\#(call)","ok":false,"message":"No","code":"ai_sharing_required","sharingRequired":{"provider":"lab","name":"Lab"}}"#)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { question.asked == 1 })
        #expect(screen.acts.count == 1 && screen.alert == nil)
        return screen
    }

    @Test("an answer whose provider is allowed only now goes once more, also when its page is closed", arguments: [false, true])
    func anAnswerAllowedNow(isLeft: Bool) async throws {
        let question = ScriptedSharingQuestion()
        let screen = try await asked(question, isLeft: isLeft)
        defer { hideTestWindow(screen.window) }
        if !isLeft {
            screen.layout()
            #expect(screen.button("links", "links.again") == nil, "It is still on its way")
        }
        question.answer(true)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.actedRows == ["links.again", "links.again"] })
        try screen.answer(ok: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.page.held.isEmpty })
        #expect(screen.acts.count == 2 && screen.alert == nil && screen.page.failures.isEmpty)
    }

    @Test("after Not Now nothing goes: the card has its buttons again, and on a closed page he is told", arguments: [false, true])
    func anAnswerNotAllowed(isLeft: Bool) async throws {
        let question = ScriptedSharingQuestion()
        let screen = try await asked(question, isLeft: isLeft)
        defer { hideTestWindow(screen.window) }
        question.answer(false)
        if isLeft {
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.alert != nil })
            #expect(screen.alert?.message?.hasPrefix("The schedule “Broken links” failed") == true && screen.alert?.message?.contains("Nothing was sent") == true)
            screen.window.rootViewController?.dismiss(animated: false)
        } else {
            #expect(await screen.shows { screen.button("links", "links.again") != nil })
            #expect(screen.page.failures["links"]?.contains("Nothing was sent") == true && screen.alert == nil)
        }
        #expect(screen.acts.count == 1 && screen.page.held.isEmpty)
    }

    // MARK: Locks

    @Test("a refusal about a chat that is locked by then says nothing of it")
    func aRefusalOfALockedChat() async throws {
        let serverId = "sha256:cards-refusal-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "cards-refusal.test"))
        let locks = try makeTestLocks()
        let screen = try Screen(undoTime: .seconds(60), root: root)
        defer { hideTestWindow(screen.window) }
        screen.page.scopedLocks = locks
        // The card's own link names its chat.
        guard case .object(var page) = try Self.page("cards"), case .array(let sections) = page["sections"], case .object(var links) = sections[0],
              case .array(var rows) = links["rows"], case .object(var head) = rows[0] else { throw CocoaError(.coderReadCorrupt) }
        head["link"] = .string("oppi://session/8a7f2c31")
        rows[0] = .object(head)
        links["rows"] = .array(rows)
        page["sections"] = .array([.object(links)])
        try await screen.draw(.object(page))
        try screen.tap("links", "links.again")
        screen.page.navigationController?.setViewControllers([UIViewController()], animated: false)
        #expect(await waitForMainActorCondition { screen.acts.count == 1 && screen.page.view.window == nil })
        locks.lock(.session(serverId: serverId, sessionId: "8a7f2c31"))
        try screen.answer(ok: false, message: "The schedule is private.")
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.alert != nil })
        #expect(screen.alert?.title == "Your answer wasn\u{2019}t taken" && screen.alert?.message == "Unlock the chat to see it")
        screen.window.rootViewController?.dismiss(animated: false)
    }

    @Test("an answer's result from a server the page no longer shows leaves the page as it is")
    func aResultOfAnotherServer() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        try screen.tap("links", "links.again")
        // Kept while its result is due, as the old server's connection keeps it.
        let before = screen.page.stream
        screen.page.sendHeldAnswers()
        #expect(await waitForMainActorCondition { screen.acts.count == 1 })
        let other = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(other.window) }
        screen.page.stream = other.page.stream
        screen.page.held = [:]
        #expect(await screen.shows { screen.button("links", "links.leave") != nil })
        try screen.tap("links", "links.leave")
        try screen.answer(ok: false, message: "This is already answered.")
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { screen.alert != nil }, "He still hears of it")
        #expect(screen.page.failures.isEmpty && screen.page.held["links"]?.title == "Leave it")
        screen.window.rootViewController?.dismiss(animated: false)
        withExtendedLifetime(before) {}
    }

    /// `page` with `fields` on the first row of its section at `index`.
    private static func with(_ fields: [String: JSONValue], onSection index: Int, of page: JSONValue) throws -> JSONValue {
        guard case .object(var page) = page, case .array(var sections) = page["sections"], case .object(var section) = sections[index],
              case .array(var rows) = section["rows"], case .object(let head) = rows[0] else { throw CocoaError(.coderReadCorrupt) }
        rows[0] = .object(head.merging(fields) { _, new in new })
        section["rows"] = .array(rows)
        sections[index] = .object(section)
        page["sections"] = .array(sections)
        return .object(page)
    }

    @Test("the files of a chat locked on this phone stay behind its lock on another's card and in a question")
    func lockedFiles() async throws {
        // Once unlocked its files are read: a server that is not reached.
        TestURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        defer { TestURLProtocol.handler = nil }
        let serverId = "sha256:cards-lock-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "cards-lock.test"))
        let locks = try makeTestLocks([.success])
        locks.lock(.session(serverId: serverId, sessionId: "8a7f2c31"))
        let screen = try Screen(undoTime: .seconds(60), root: root)
        defer { hideTestWindow(screen.window) }
        screen.page.scopedLocks = locks
        // What shows the files is about an open project.
        let open: [String: JSONValue] = ["link": .string("oppi://session/open"), "home": .object(["session": .string("open"), "workspace": .string("garden")])]
        try await screen.draw(try Self.with(open, onSection: 2, of: Self.page("cards")))
        func artifacts() -> [String] { screen.page.view.descendants(of: UIControl.self).compactMap(\.accessibilityIdentifier).filter { $0.contains(".artifact.") } }
        func unlock() -> UIButton? { screen.page.view.descendants(of: UIButton.self).first { $0.accessibilityLabel == "Unlock to See the Files" } }
        #expect(await screen.shows { artifacts().count == 1 && unlock() != nil }, "Only the file of the server's own: \(artifacts())")
        let locked = PluginScreenRow.Artifact(file: "beds/plan.png", session: "8a7f2c31", name: "plan.png")
        #expect(screen.page.access(to: locked).identity.sessionID == nil)

        try await screen.draw(try Self.with(open, onSection: 0, of: Self.page("cardQuestion")))
        #expect(await screen.shows { screen.page.view.descendants(of: AskOptionControl.self).count == 4 && unlock() != nil })
        #expect(!screen.page.view.descendants(of: ArtifactPreviewView.self).contains { !$0.isHiddenInTree })
        try #require(unlock()).sendActions(for: .primaryActionTriggered)
        #expect(await screen.shows { unlock() == nil && screen.page.view.descendants(of: ArtifactPreviewView.self).contains { !$0.isHiddenInTree } })
    }

    // MARK: Layout

    @Test("only two buttons that both fit half the card stand side by side, and none at a large text size")
    func besideOrStacked() {
        for widths in [[80, 90], [145, 145]] as [[CGFloat]] {
            #expect(PageButtonsView.standBeside(widths, in: 300, isLarge: false))
            #expect(!PageButtonsView.standBeside(widths, in: 300, isLarge: true))
        }
        for widths in [[80, 160], [146, 20], [60, 60, 60], [290]] as [[CGFloat]] {
            #expect(!PageButtonsView.standBeside(widths, in: 300, isLarge: false))
        }
    }

    @Test("a card draws its short pair in one row, and answers with a reason each under the other")
    func theCardsButtons() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cards"))
        let (again, leave) = (try #require(screen.button("links", "links.again")), try #require(screen.button("links", "links.leave")))
        let frames = [leave, again].map { $0.convert($0.bounds, to: screen.window) }
        #expect(frames[0].midY == frames[1].midY && frames[0].maxX < frames[1].minX, "\(frames)")
        #expect(frames.allSatisfy { $0.height >= 44 })
        let (yes, no) = (try #require(screen.button("water", "water.yes")), try #require(screen.button("water", "water.no")))
        #expect(yes.convert(yes.bounds, to: screen.window).maxY < no.convert(no.bounds, to: screen.window).minY)
        #expect(yes.accessibilityHint == "The soil sensor reads 18 %.")
        // One card is one cell: the headline whole, and the swipe on all of it.
        let headline = screen.page.collectionView.visibleCells.flatMap { $0.descendants(of: UILabel.self) }.first { $0.text == "The schedule “Broken links” failed" }
        #expect(headline?.numberOfLines == 0)
        let titles = screen.page.collectionView.visibleCells.flatMap { $0.descendants(of: UILabel.self) }.compactMap(\.text)
        #expect(!titles.contains("Schedules · Website"), "The card says it itself")
    }

    @Test("the main choice stands right in a pair and first in a stack, and each choice answers for itself", arguments: [true, false])
    func theMainChoicesPlace(isSentFirst: Bool) async throws {
        let screen = try Screen(undoTime: .milliseconds(20))
        defer { hideTestWindow(screen.window) }
        func card(_ id: String, _ main: String, _ other: String) -> String {
            let button = { (row: String, title: String, more: String) in #"{"kind":"button","id":"\#(id).\#(row)","title":"\#(title)","action":"answer","undo":true\#(more)}"# }
            let main = button("main", main, #","as":"main""#), other = button("other", other, "")
            return #"{"id":"\#(id)","card":true,"rows":[{"kind":"item","id":"\#(id).head","title":"It failed"},\#((isSentFirst ? [main, other] : [other, main]).joined(separator: ","))]}"#
        }
        let long = "Run it again from the start with the same words"
        let page = #"{"title":"Asks","sections":[\#(card("pair", "Run again", "Leave it")),\#(card("stack", long, "Leave it as it is"))]}"#
        try await screen.draw(try JSONDecoder().decode(JSONValue.self, from: Data(page.utf8)))
        func frame(_ section: String, _ row: String) throws -> CGRect {
            let button = try #require(screen.button(section, "\(section).\(row)"))
            return button.convert(button.bounds, to: screen.window)
        }
        let (run, leave) = (try frame("pair", "main"), try frame("pair", "other"))
        #expect(run.midY == leave.midY && leave.maxX < run.minX, "\(leave) \(run)")
        #expect(try frame("stack", "main").maxY < frame("stack", "other").minY)
        // What stands right, and what stands first, is what its title says.
        #expect(screen.button("pair", "pair.main")?.accessibilityLabel == "Run again" && screen.button("stack", "stack.main")?.accessibilityLabel == long)
        for (section, row) in [("pair", "pair.main"), ("stack", "stack.other")] {
            try screen.tap(section, row)
            #expect(await screen.shows { screen.actedRows.last == row }, "\(screen.actedRows)")
        }
        #expect(screen.actedRows == ["pair.main", "stack.other"])
    }

    @Test("one main button a card: a second is a normal one, and so is a word this app does not know")
    func meanings() {
        func button(_ word: String?, _ destructive: Bool = false) -> PageButton {
            PageButton(title: "", meaning: PageButtonMeaning(word: word, isDestructive: destructive), identifier: "") {}
        }
        let made = PageButton.withOneMain([button("main"), button("main"), button("festive"), button(nil, true), button(nil)])
        #expect(made.map(\.meaning) == [.main, .normal, .normal, .careful, .normal])
    }

    @Test("the deeper blue of a floating button carries white words", arguments: [0x7AA2F7, 0x2966A8, 0xFFD60A] as [UInt32])
    func glassAccentCarriesWhite(hex: UInt32) {
        let color = UIColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
        #expect(SettingsStyle.contrast(PageButtonStyle.glassAccent(color), .white, isDark: true) >= 4.5)
    }

    // MARK: Foot and choice

    @Test("a question's page floats Send and Decline, shows every option, and a second tap takes a pick back")
    func theQuestionsPage() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(try Self.page("cardQuestion"))
        let foot = try #require(screen.page.foot)
        #expect(foot.descendants(of: UIButton.self).compactMap(\.accessibilityLabel) == ["Decline", "Send answer"])
        #expect(!screen.page.collectionView.descendants(of: UIButton.self).contains { $0.accessibilityLabel == "Decline" })
        #expect(screen.page.navigationItem.rightBarButtonItems?.contains { $0.title == "Send answer" } != true)
        let lists = screen.page.collectionView.descendants(of: AskOptionListView.self)
        let list = try #require(lists.first { $0.descendants(of: AskOptionControl.self).count == 2 && $0.descendants(of: AskOptionControl.self)[0].accessibilityIdentifier == "ask.option.0" })
        let options = list.descendants(of: AskOptionControl.self)
        #expect(options.map(\.accessibilityIdentifier) == ["ask.option.0", "ask.option.1"], "No row for none")
        options[1].sendActions(for: .touchUpInside)
        #expect(screen.page.draft["pick"] == .string("1"))
        screen.layout()
        options[1].sendActions(for: .touchUpInside)
        #expect(screen.page.draft["pick"] == .string(""))
        // Several picks are the switches they were for the server, each with a box.
        let beds = lists.flatMap { $0.descendants(of: AskOptionControl.self) }.filter { $0.accessibilityIdentifier?.contains("beds.") == true }
        #expect(beds.map(\.accessibilityValue) == ["Selected, multi-select", "Not selected, multi-select"])
        beds.forEach { $0.sendActions(for: .touchUpInside) }
        #expect(screen.page.draft["beds.leeks"] == .bool(false) && screen.page.draft["beds.beans"] == .bool(true))
        #expect(screen.page.draft["beds.picks"] == nil)
        // Send is off while none of its answers is there: no pick, no box, no words.
        func send() -> Bool? {
            screen.layout()
            return foot.descendants(of: UIButton.self).first { $0.accessibilityLabel == "Send answer" }?.isEnabled
        }
        #expect(send() == true)
        screen.page.change("beds.beans", to: .bool(false))
        #expect(send() == false)
        #expect(foot.descendants(of: UIButton.self).first { $0.accessibilityLabel == "Decline" }?.isEnabled == true)
        for (words, isOn) in [(" ", false), ("Darker", true), ("", false)] {
            screen.page.type(words, into: "remark")
            #expect(send() == isOn, "\(words)")
        }
        screen.page.change("pick", to: .string("1"))
        #expect(send() == true)
        // The list scrolls clear of the row.
        #expect(screen.page.collectionView.contentInset.bottom > 40)
    }

    @Test("a form in rows needs one switch on, or words")
    func aFormInRows() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        try await screen.draw(.object([
            "title": .string("Question"),
            "sections": .array([.object(["id": .string("a"), "rows": .array([
                .object(["kind": .string("toggle"), "id": .string("leeks"), "label": .string("Leeks"), "value": .bool(false)]),
                .object(["kind": .string("field"), "id": .string("words"), "placeholder": .string("A remark")]),
            ])])]),
            "submit": .object(["title": .string("Send"), "action": .string("submit"), "requiresAny": .array([.string("leeks"), .string("words")])]),
        ]))
        func send() -> Bool? {
            screen.layout()
            return screen.page.navigationItem.rightBarButtonItems?.first { $0.title == "Send" }?.isEnabled
        }
        #expect(send() == false)
        screen.page.change("leeks", to: .bool(true))
        #expect(send() == true)
        screen.page.change("leeks", to: .bool(false))
        #expect(send() == false)
    }

    @Test("a page without the new fields draws as it did: a row for each button, its header, no card")
    func anOlderPluginsPage() async throws {
        let screen = try Screen(undoTime: .seconds(60))
        defer { hideTestWindow(screen.window) }
        let page = JSONValue.object([
            "title": .string("Inbox"), "note": .string("Waiting for me"),
            "sections": .array([.object([
                "id": .string("a"), "header": .string("Plugin · Website"),
                "rows": .array([
                    .object(["kind": .string("item"), "id": .string("words"), "title": .string("Paint it?"), "symbol": .string("questionmark.circle")]),
                    .object(["kind": .string("button"), "id": .string("yes"), "title": .string("Yes"), "action": .string("answer")]),
                    .object(["kind": .string("button"), "id": .string("no"), "title": .string("No"), "action": .string("answer")]),
                ]),
            ])]),
        ])
        try await screen.draw(page)
        #expect(screen.page.shownItems == ["\u{1}note", "words", "yes", "no"])
        #expect(screen.page.foot == nil && screen.page.blocks.isEmpty)
        // A plain row answers a touch, as before.
        try #require(screen.button("a", "yes")).sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { screen.actedRows == ["yes"] }, "It sends at once")
    }
}

extension UIView {
    var isHiddenInTree: Bool { isHidden || superview?.isHiddenInTree == true }

    func descendants<T: UIView>(of type: T.Type) -> [T] {
        subviews.flatMap { [$0 as? T].compactMap(\.self) + $0.descendants(of: type) }
    }
}
