import Foundation
import Testing
import UIKit
@testable import Oppi

/// Send to Chat in the menu of a server's thing: whether it is there, which chat gets the chip, and what a refusal says.
@Suite("Send to Chat", .serialized)
@MainActor
struct SendToChatTests {
    private static let chip = ThingCard(title: "Harvest plan", symbol: "leaf", type: "Board", link: "oppi://thing/board?server=\(ThingRig.orchard)")

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    private struct Shown {
        let rig: ThingRig
        let screen: ServerItemViewController
        let window: UIWindow
        let opened = TestOpenRequestRecorder()

        @MainActor var send: UIAction? { screen.navigationItem.rightBarButtonItem?.menu?.children.last as? UIAction }
        @MainActor func handed(_ chat: String) -> [ThingCard] { rig.root.navigation.panes.handedThings(for: chat) }
        @MainActor func end() {
            hideTestWindow(window)
            rig.end()
        }
    }

    /// The thing `board` of Orchard, one the app itself can't draw, on screen.
    private func show(home: String, sends: Bool = true) async throws -> Shown {
        let rig = try await ThingRig()
        rig.answers["orchard GET /things/board"] = ThingRig.thing("board", home: home)
        rig.answers["orchard GET /things/board/mention"] = #"{"chip":{"title":"Harvest plan","symbol":"leaf","type":"Board","link":"\#(Self.chip.link)"}}"#
        if sends { rig.root.coordinator.connection(for: ThingRig.orchard)?.serverCapabilities?.chatOffers = .init(version: 1) }
        try rig.places.set(ServerPlaces.itemEntry, "board", #"{"title":"Harvest plan","show":"elsewhere"}"#)
        let screen = try #require(rig.restored(PaneStackEntry(serverId: ThingRig.orchard, route: .thing("board"))) as? ServerItemViewController)
        let shown = Shown(rig: rig, screen: screen, window: rig.show(screen))
        rig.opener._openRequestObserverForTesting = { [opened = shown.opened] in opened.record($0) }
        #expect(await eventually { screen.navigationItem.title == "Harvest plan" })
        return shown
    }

    @Test func aThingGoesToTheChatItLivesInAndThatChatOpens() async throws {
        let shown = try await show(home: #"{"session":"s-1","workspace":"p-1"}"#)
        defer { shown.end() }
        #expect(await eventually { shown.send?.title == "Send to Chat" })
        shown.send?.performWithSender(nil, target: nil)
        #expect(await eventually { shown.handed("s-1") == [Self.chip] })
        #expect(shown.rig.asked.last == "orchard GET /things/board/mention?session=s-1", "asked for that chat: its agents may not read it")
        #expect(shown.opened.requests == [.session(SessionOpen(serverId: ThingRig.orchard, sessionId: "s-1", workspaceId: "p-1", origin: .link))])
    }

    @Test func oneThatLivesInNoChatGoesBackToTheChatItWasOpenedFrom() async throws {
        let shown = try await show(home: #"{"session":null,"workspace":"p-1"}"#)
        defer { shown.end() }
        let below = ChatRouteViewController(target: .init(serverId: ThingRig.orchard, sessionId: "s-2", workspaceId: "p-1"), root: shown.rig.root)
        let stack = try #require(shown.screen.navigationController)
        stack.setViewControllers([below, shown.screen], animated: false)
        #expect(await eventually { shown.send != nil })
        shown.send?.performWithSender(nil, target: nil)
        #expect(await eventually { shown.handed("s-2") == [Self.chip] && stack.topViewController === below })
        #expect(shown.opened.requests.isEmpty)
    }

    /// Opened from a chat of another server, which knows nothing of the thing and has none of its own ids.
    @Test func aChatOfAnotherServerIsNoneToSendItTo() async throws {
        let shown = try await show(home: #"{"session":null,"workspace":"p-1"}"#)
        defer { shown.end() }
        let below = ChatRouteViewController(target: .init(serverId: ThingRig.greenhouse, sessionId: "s-2", workspaceId: "p-1"), root: shown.rig.root)
        try #require(shown.screen.navigationController).setViewControllers([below, shown.screen], animated: false)
        #expect(await eventually { shown.send != nil })
        shown.send?.performWithSender(nil, target: nil)
        #expect(await eventually {
            ((shown.window.rootViewController?.presentedViewController as? UINavigationController)?.topViewController is ThingChatPicker)
        })
        #expect(!shown.rig.asked.contains { $0.hasPrefix("greenhouse") } && shown.handed("s-2").isEmpty)
    }

    @Test func theFallingLockTakesTheListOfChatsAway() async throws {
        let shown = try await show(home: #"{"session":null,"workspace":"p-1"}"#)
        defer { shown.end() }
        #expect(await eventually { shown.send != nil })
        shown.send?.performWithSender(nil, target: nil)
        func sheet() -> UIViewController? { shown.window.rootViewController?.presentedViewController }
        #expect(await eventually { (sheet() as? UINavigationController)?.topViewController is ThingChatPicker && sheet()?.isBeingPresented == false })
        ScopedLockService.shared.lock(.workspace(serverId: ThingRig.orchard, workspaceId: "p-1"))
        #expect(await eventually { sheet() == nil && shown.screen.content is ScopedLockCoverViewController })
    }

    @Test func whatOpensFromTheRowsOfAChatsThingIsBehindTheLockOfThatChat() async throws {
        let shown = try await show(home: #"{"session":"s-1","workspace":"p-1"}"#)
        defer { shown.end() }
        try shown.rig.places.set(ServerPlaces.itemEntry, "board", #"{"title":"Trays","show":"page","page":{"title":"Trays","sections":[{"id":"s","rows":[{"kind":"item","id":"t","title":"Tomato","push":"more"}]}]}}"#)
        #expect(await eventually { shown.screen.content is PluginScreenViewController })
        let about = try #require((shown.screen.content as? PluginScreenViewController)?.lockTarget(ofRow: "t"))
        #expect(!ScopedLockService.shared.isLocked(about))
        ScopedLockService.shared.lock(.session(serverId: ThingRig.orchard, sessionId: "s-1"))
        #expect(ScopedLockService.shared.isLocked(about))
    }

    @Test func whatOpensFromAThingThatMovedIsBehindTheLockOfWhereItIsNow() async throws {
        let shown = try await show(home: #"{"session":null,"workspace":"p-1"}"#)
        defer { shown.end() }
        func draw(_ title: String) throws {
            try shown.rig.places.set(ServerPlaces.itemEntry, "board", #"{"title":"\#(title)","show":"page","page":{"title":"\#(title)","sections":[{"id":"s","rows":[{"kind":"item","id":"t","title":"Tomato","push":"more"}]}]}}"#)
        }
        try draw("Trays")
        #expect(await eventually { shown.screen.content is PluginScreenViewController })
        shown.rig.answers["orchard GET /things/board"] = ThingRig.thing("board", home: #"{"session":null,"workspace":"p-2"}"#)
        shown.screen.viewWillAppear(false)
        #expect(await eventually { shown.screen.place.placeId == "p-2" })
        try draw("Moved trays")
        #expect(await eventually { shown.screen.title == "Moved trays" })
        let about = try #require((shown.screen.content as? PluginScreenViewController)?.lockTarget(ofRow: "t"))
        ScopedLockService.shared.lock(.workspace(serverId: ThingRig.orchard, workspaceId: "p-1"))
        #expect(!ScopedLockService.shared.isLocked(about))
        ScopedLockService.shared.lock(.workspace(serverId: ThingRig.orchard, workspaceId: "p-2"))
        #expect(ScopedLockService.shared.isLocked(about))
    }

    /// A server that stumbles has not said that it can't: it is asked again.
    @Test func aServerThatStumblesIsAskedAgain() async throws {
        let shown = try await show(home: #"{"session":null,"workspace":"p-1"}"#, sends: false)
        defer { shown.end() }
        shown.rig.statuses["orchard GET /things/board/mention"] = 502
        shown.rig.root.coordinator.connection(for: ThingRig.orchard)?.serverCapabilities?.chatOffers = .init(version: 1)
        shown.screen.setNeedsUpdateProperties()
        #expect(await eventually { shown.rig.asked.last == "orchard GET /things/board/mention" })
        try await Task.sleep(for: .milliseconds(100))
        #expect(shown.send == nil)
        shown.rig.statuses = [:]
        shown.screen.setNeedsUpdateProperties()
        #expect(await eventually { shown.send?.title == "Send to Chat" })
    }

    @Test func besideAChatItGoesThereAndNothingMoves() async throws {
        let shown = try await show(home: #"{"session":null,"workspace":"p-1"}"#)
        defer { shown.end() }
        shown.rig.root.navigation.mainPaneRoute = PaneStack(
            place: .allSessions, stack: [.session(.init(serverId: ThingRig.orchard, sessionId: "s-3", workspaceId: "p-1"))]
        )
        #expect(await eventually { shown.send != nil })
        shown.send?.performWithSender(nil, target: nil)
        #expect(await eventually { shown.handed("s-3") == [Self.chip] })
        #expect(shown.opened.requests.isEmpty)
    }

    @Test func fromNoChatHePicksOneAndNoLockedOneIsNamed() async throws {
        let shown = try await show(home: #"{"session":null,"workspace":"p-1"}"#)
        defer { shown.end() }
        let store = try #require(shown.rig.root.coordinator.connection(for: ThingRig.orchard)?.sessionStore)
        for (index, name) in ["Garden", "Diary", "Shed"].enumerated() {
            store.upsert(makeTestSession(id: "s-\(index + 5)", workspaceId: "p-1", name: name, lastActivity: Date(timeIntervalSince1970: Double(index))))
        }
        ScopedLockService.shared.lock(.session(serverId: ThingRig.orchard, sessionId: "s-6"))
        #expect(await eventually { shown.send != nil })
        shown.send?.performWithSender(nil, target: nil)
        func picker() -> ThingChatPicker? { (shown.screen.presentedViewController as? UINavigationController)?.topViewController as? ThingChatPicker
            ?? (shown.window.rootViewController?.presentedViewController as? UINavigationController)?.topViewController as? ThingChatPicker }
        #expect(await eventually { picker()?.shownItems == ["s-7", "s-5"] })
        func row(_ id: String, in view: UIView?) -> UIControl? {
            guard let view else { return nil }
            if view.accessibilityIdentifier == id { return view as? UIControl }
            return view.subviews.lazy.compactMap { row(id, in: $0) }.first
        }
        #expect(await eventually { row("thing.chats.s-5", in: picker()?.view) != nil })
        row("thing.chats.s-5", in: picker()?.view)?.sendActions(for: .touchUpInside)
        #expect(await eventually { shown.handed("s-5") == [Self.chip] })
        #expect(await eventually { shown.opened.requests.count == 1 })
    }

    @Test func pinStandsBesideItWhateverDrawsTheThing() async throws {
        let shown = try await show(home: #"{"session":null,"workspace":"p-1"}"#)
        defer { shown.end() }
        let connection = try #require(shown.rig.root.coordinator.connection(for: ThingRig.orchard))
        connection.serverCapabilities?.pins = .init(version: 0, targets: ["thing"])
        func pin() -> String? { shown.screen.navigationItem.pinnedTrailingGroup?.barButtonItems.first?.accessibilityIdentifier }
        #expect(await eventually { pin() == "serverItem.pin" && shown.send?.title == "Send to Chat" })

        try shown.rig.places.set(ServerPlaces.itemEntry, "board", #"{"title":"Trays","show":"page","page":{"title":"Trays","sections":[{"id":"s","rows":[{"kind":"value","id":"t","label":"Tomato","value":"24"}]}]}}"#)
        #expect(await eventually { (shown.screen.content as? PluginScreenViewController)?.pinMenu?().map(\.title) == ["Send to Chat"] })
        #expect(pin() == "serverItem.pin")

        shown.rig.answers["orchard GET /items/board/content"] = "# Plan"
        try shown.rig.places.set(ServerPlaces.itemEntry, "board", ##"{"title":"Plan","show":"file","name":"Plan.md","rev":"1","bytes":6}"##)
        #expect(await eventually {
            let menu = (shown.screen.content as? FileViewerViewController)?.reader?.readerBar.documentActions ?? []
            return menu.contains { $0 is UIDeferredMenuElement } && menu.contains { $0.title == "Send to Chat" }
        })
    }

    @Test func aChatWhoseAgentsCantReadItGetsNothingAndTheWordsSayWhy() async throws {
        let shown = try await show(home: #"{"session":"s-1","workspace":"p-1"}"#)
        defer { shown.end() }
        #expect(await eventually { shown.send != nil })
        shown.rig.refusals["orchard GET /things/board/mention?session=s-1"] = "This chat's agents can't read it."
        shown.send?.performWithSender(nil, target: nil)
        #expect(await eventually {
            (Router.topPresenter(from: shown.screen) as? UIAlertController)?.message == "This chat's agents can't read it."
        })
        #expect(shown.handed("s-1").isEmpty && shown.opened.requests.isEmpty)
    }

    @Test(arguments: ["refused", "older"])
    func whatTheServerCantSendHasNoSuchCommand(_ why: String) async throws {
        let shown = try await show(home: #"{"session":null,"workspace":"p-1"}"#, sends: false)
        defer { shown.end() }
        if why == "refused" {
            shown.rig.refusals["orchard GET /things/board/mention"] = "Agents get nothing of it."
            shown.rig.root.coordinator.connection(for: ThingRig.orchard)?.serverCapabilities?.chatOffers = .init(version: 1)
            shown.screen.setNeedsUpdateProperties()
            #expect(await eventually { shown.rig.asked.last == "orchard GET /things/board/mention" })
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(shown.screen.navigationItem.rightBarButtonItem == nil)
        #expect(shown.rig.asked.contains { $0.contains("mention") } == (why == "refused"))
    }
}
