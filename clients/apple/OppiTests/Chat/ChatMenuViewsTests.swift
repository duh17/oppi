import Foundation
import Testing
import UIKit
@testable import Oppi

/// The views a server lists for every chat's … menu (`/server/info` `chat`, `inMenu`), and what their pages lead back to.
@Suite("Views in a chat's menu", .serialized)
@MainActor
struct ChatMenuViewsTests {
    private static func listing(_ json: String) throws -> PluginScreenSidebarEntry {
        try JSONDecoder().decode(PluginScreenSidebarEntry.self, from: Data(json.utf8))
    }

    private static let almanac = #"{"id":"acme.almanac","title":"Almanac","icon":"calendar","order":0,"scopes":["session"],"at":"chat","opens":"pane","size":"wide","inMenu":true}"#
    private static let tides = #"{"id":"acme.tides","title":"Tides","icon":"no.such.symbol","order":1,"scopes":["session"],"at":"chat","opens":"pane","size":"regular","inMenu":true}"#
    private static let board = #"{"id":"example-board","title":"Board","icon":"list.bullet","order":0,"scopes":["session"],"at":"chat","opens":"drawer","size":"regular"}"#

    private static func items(_ rig: ChatRig) -> [UIAction] {
        rig.chat.barItems.hiddenTopBarItems().flatMap { ($0 as? UIMenu)?.children ?? [] }.compactMap { $0 as? UIAction }
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    @Test func theMenuListsThemAfterTheAppsOwnAndNoneThatHasAPill() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        rig.connect()
        #expect(await eventually { rig.chat.session?.engine == .durable })
        // A server from before chat views, then one whose views all have pills.
        let own = Self.items(rig).map(\.title)
        #expect(!own.isEmpty)
        rig.connection.serverCapabilities?.pluginChat = [try Self.listing(Self.board)]
        #expect(Self.items(rig).map(\.title) == own)

        rig.connection.serverCapabilities?.pluginChat = try [Self.board, Self.almanac, Self.tides].map(Self.listing)
        let items = Self.items(rig)
        #expect(items.map(\.title) == own + ["Almanac", "Tides"])
        #expect(items.suffix(2).map(\.accessibilityIdentifier) == ["chat.toolbar.menu.view.acme.almanac", "chat.toolbar.menu.view.acme.tides"])
        #expect(items.allSatisfy { $0.image != nil }, "a symbol this iOS doesn't have shows as the app's own for plugins")
        #expect(rig.chat.chatViews.pills.isEmpty)
    }

    @Test func aTapOpensItsFirstPageInThisChat() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        rig.connect()
        #expect(await eventually { rig.chat.session?.engine == .durable })
        rig.connection.serverCapabilities?.pluginChat = [try Self.listing(Self.almanac)]
        Self.items(rig).last?.performWithSender(nil, target: nil)
        #expect(await eventually { rig.chat.navigationController?.topViewController is PluginScreenViewController })
        let page = try #require(rig.chat.navigationController?.topViewController as? PluginScreenViewController)
        #expect(page.entry == "acme.almanac")
        #expect(page.scope == "session:\(rig.sessionId)")
        #expect(page.page == "list")
        #expect(page.title == "Almanac")

        // A message of this chat: the page gives way to it. One of another chat goes the way of every link.
        page.openLink("oppi://session/elsewhere?at=7")
        #expect(rig.opened.requests.count == 1)
        page.openLink("oppi://session/\(rig.sessionId)?at=41")
        #expect(await eventually { rig.chat.navigationController?.topViewController === rig.chat })
        #expect(rig.opened.requests.count == 1)
        #expect(rig.root.navigation.panes.pendingEntry(for: rig.sessionId) == 41)
    }

    /// On an iPad a view opens beside the chat. One that stood there when the app was left comes back once the server
    /// has said what views it has, which a launch learns after it shows the chat.
    @Test func aViewBesideTheChatComesBackAsItselfAfterALaunch() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        let capabilities = rig.connection.serverCapabilities
        rig.connection.serverCapabilities = nil
        rig.root.navigation.panes.openPanel(.panel(session: rig.sessionId, id: "acme.almanac", page: nil), beside: rig.sessionId)
        let stack = try #require(rig.chat.navigationController)
        rig.present(UIViewController())
        let panes = PaneHostController(primary: stack, panes: rig.root.navigation.panes)
        panes.traitOverrides.horizontalSizeClass = .regular
        rig.present(panes)
        try #require(rig.chat.opensPanelsBeside)
        rig.connect()
        #expect(await eventually { rig.chat.session?.engine == .durable })

        rig.connection.serverCapabilities = capabilities
        rig.connection.serverCapabilities?.pluginChat = [try Self.listing(Self.almanac)]
        #expect(await eventually { rig.chat.attachedLeaf.mountedScreen != nil })
        #expect((rig.chat.attachedLeaf.mountedScreen as? PluginScreenViewController)?.entry == "acme.almanac")

        // Closed, a tap in the menu opens it there again.
        rig.chat.showPanel(nil)
        #expect(await eventually { rig.chat.attachedLeaf.mountedScreen == nil })
        Self.items(rig).last?.performWithSender(nil, target: nil)
        #expect(await eventually { (rig.chat.attachedLeaf.mountedScreen as? PluginScreenViewController)?.entry == "acme.almanac" })
    }

    @Test func aTileThatLeadsToAMessageSaysItsOwnWordsNotTheChats() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        let page = PluginScreenViewController(
            entry: "acme.almanac", scope: "session:\(rig.sessionId)", page: "list", title: "", root: rig.root, connection: rig.connection
        )
        func drawing(_ link: String) throws -> PluginScreenTileDrawing {
            page.tileDrawing(try JSONDecoder().decode(PluginScreenRow.self, from: Data(
                #"{"kind":"item","id":"p","title":"Picture","subtitle":"2h · Pi","symbol":"photo","link":"\#(link)"}"#.utf8
            )))
        }
        guard case .tile(let tile) = try drawing("oppi://session/\(rig.sessionId)?at=4") else {
            Issue.record("drawn as the chat")
            return
        }
        #expect(tile.title == "Picture")
        #expect(tile.detail == "2h · Pi")
        guard case .session = try drawing("oppi://session/\(rig.sessionId)") else {
            Issue.record("a link to the chat itself is the chat")
            return
        }
    }

    /// The chat's lock holds all of a view whose server says so, and leaves the names of any other's.
    @Test func theChatsLockHoldsAViewWholeWhereItsServerSaysSo() async throws {
        let rig = try await ChatRig()
        defer { rig.close() }
        let whole = #"{"id":"acme.almanac","title":"Almanac","icon":"calendar","order":0,"scopes":["session"],"at":"chat","opens":"pane","inMenu":true,"lockedWhole":true}"#
        rig.connection.serverCapabilities?.pluginChat = try [whole, Self.tides].map(Self.listing)
        let page = try #require(rig.chat.makeChatViewScreen("acme.almanac", page: nil, closes: false))
        #expect(page.locks.about != nil && page.locks.about == page.scopedChatLockTarget)
        #expect(rig.chat.makeChatViewScreen("acme.tides", page: nil, closes: false)?.locks.about == nil)
        #expect(rig.chat.makeChatViewScreen("acme.unlisted", page: nil, closes: false)?.locks.about == page.scopedChatLockTarget, "its pill came before its listing")
        let drawer = rig.chat.chatViewDrawerHost()
        #expect(drawer.makePage(ChatViewPill(id: "acme.almanac", title: "Almanac"), {})?.locks.about == page.scopedChatLockTarget)
        #expect(drawer.makePage(ChatViewPill(id: "acme.unlisted", title: "Unlisted"), {})?.locks.about == page.scopedChatLockTarget)
        #expect(drawer.makePage(ChatViewPill(id: "acme.tides", title: "Tides"), {})?.locks.about == nil)
    }

    /// An arrow says that a row leads to a page, however the page names it.
    @Test func aRowThatLeadsToAPageHasAnArrow() throws {
        func leads(_ target: String) throws -> Bool {
            try JSONDecoder().decode(PluginScreenRow.self, from: Data(#"{"kind":"item","id":"a","title":"Almanac",\#(target)}"#.utf8)).opensPage
        }
        for page in [
            #""push":"month""#, #""place":"g""#, #""link":"oppi://panel?workspace=g&id=acme.almanac""#,
            #""link":"oppi://panel?session=s&id=acme.almanac&page=month""#, #""link":"oppi://panel?id=acme.almanac""#,
        ] { #expect(try leads(page), "\(page)") }
        for other in [
            #""subtitle":"Nothing""#, #""link":"oppi://session/s""#, #""link":"oppi://file?session=s&path=a.md""#,
            #""link":"oppi://thing/t""#, #""url":"https://example.com/""#, #""place":"g","placeItem":"t""#,
        ] { #expect(try !leads(other), "\(other)") }
    }
}
