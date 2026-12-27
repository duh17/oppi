import Foundation
import Testing
@testable import Oppi

/// The values behind a chat's tabs: what opens, shows, closes, survives the
/// limit, and what one chat remembers for the next visit.
@Suite("Chat tabs")
@MainActor
struct ChatTabsTests {
    private func tabs(_ contents: [String], shown: String? = nil) -> ChatTabs<String> {
        var tabs = ChatTabs<String>()
        for content in contents {
            _ = tabs.open(content, preview: false, shows: false)
        }
        if let shown { tabs.show(shown) }
        return tabs
    }

    // MARK: Switch

    @Suite("Chat tabs switch", .serialized)
    @MainActor
    struct SwitchTests {
        @Test func shipsOffAndOverrideWins() {
            #expect(ChatTabsSwitch.ships == .off)
            #expect(ChatTabsSwitch.level == .off)
            #expect(ChatTabsSwitch.Level.off < .beside)
            #expect(ChatTabsSwitch.Level.beside < .everywhere)
            ChatTabsSwitch.override = .everywhere
            defer { ChatTabsSwitch.override = nil }
            #expect(ChatTabsSwitch.level == .everywhere)
            ChatTabsSwitch.override = .beside
            #expect(ChatTabsSwitch.level == .beside)
        }

        @Test func theDebugDefaultNamesTheSwitch() {
            let key = "\(AppIdentifiers.subsystem).test.chatTabs"
            let defaults = UserDefaults.standard
            defer {
                defaults.removeObject(forKey: key)
                ChatTabsSwitch.override = nil
            }
            ChatTabsSwitch.override = nil
            defaults.set("everywhere", forKey: key)
            #expect(ChatTabsSwitch.level == .everywhere)
            defaults.set("beside", forKey: key)
            #expect(ChatTabsSwitch.level == .beside)
            defaults.set("off", forKey: key)
            #expect(ChatTabsSwitch.level == .off)
            // An unknown word leaves the unit-test process at off.
            defaults.set("later", forKey: key)
            #expect(ChatTabsSwitch.level == .off)
        }
    }

    // MARK: Open

    @Test func openingAnOpenTabKeepsTheOrderAndShowingShowsIt() {
        var tabs = ChatTabs<String>()
        #expect(tabs.order.isEmpty)
        #expect(tabs.shown == nil)
        #expect(tabs.preview == nil)
        #expect(tabs.new.isEmpty)
        #expect(tabs.recency.isEmpty)

        let firstOpen = tabs.open("a", preview: false)
        #expect(firstOpen == [])
        #expect(tabs.order == ["a"])
        #expect(tabs.shown == "a")
        #expect(tabs.recency == ["a"])
        #expect(tabs.new.isEmpty)

        let secondOpen = tabs.open("b", preview: false, shows: false)
        #expect(secondOpen == [])
        #expect(tabs.order == ["a", "b"])
        #expect(tabs.shown == "a")
        #expect(tabs.new == ["b"])

        let againOpen = tabs.open("a", preview: false, shows: false)
        #expect(againOpen == [])
        #expect(tabs.order == ["a", "b"], "an open tab keeps its place")
        #expect(tabs.shown == "a")
        #expect(tabs.new == ["b"])

        let shownOpen = tabs.open("b", preview: false)
        #expect(shownOpen == [])
        #expect(tabs.order == ["a", "b"])
        #expect(tabs.shown == "b", "shows brings an open tab forward")
        #expect(tabs.new.isEmpty)
        #expect(tabs.recency == ["b", "a"])
    }

    @Test func openingALaterTabPreviewReplacesTheOldPreviewInPlace() {
        var tabs = ChatTabs<String>()
        _ = tabs.open("a", preview: false)
        _ = tabs.open("p1", preview: true)
        #expect(tabs.order == ["a", "p1"])
        #expect(tabs.preview == "p1")
        #expect(tabs.shown == "p1")

        let closed = tabs.open("p2", preview: true)
        #expect(closed == ["p1"])
        #expect(tabs.order == ["a", "p2"], "the new preview takes the old one's place")
        #expect(tabs.preview == "p2")
        #expect(tabs.shown == "p2")
        #expect(tabs.recency == ["p2", "a"])
        #expect(!tabs.new.contains("p1"))
    }

    @Test func aProtectedPreviewBecomesAKeptTabWhenANewPreviewOpens() {
        var tabs = ChatTabs<String>()
        _ = tabs.open("a", preview: false)
        _ = tabs.open("p1", preview: true)
        let closed = tabs.open("p2", preview: true, protecting: ["p1"])
        #expect(closed.isEmpty, "a protected preview is not closed")
        #expect(tabs.order == ["a", "p1", "p2"], "the old preview is kept where it was and the new one is appended")
        #expect(tabs.preview == "p2")
        #expect(tabs.shown == "p2")
        #expect(tabs.recency == ["p2", "p1", "a"])
    }

    @Test func openingAPreviewWithShowsFalseJoinsNew() {
        var tabs = ChatTabs<String>()
        _ = tabs.open("a", preview: false)
        _ = tabs.open("p", preview: true, shows: false)
        #expect(tabs.order == ["a", "p"])
        #expect(tabs.preview == "p")
        #expect(tabs.shown == "a")
        #expect(tabs.new == ["p"])
        #expect(tabs.recency == ["a"])
    }

    @Test func openingWithoutPreviewStopsBeingThePreview() {
        var tabs = ChatTabs<String>()
        _ = tabs.open("p", preview: true)
        #expect(tabs.preview == "p")
        _ = tabs.open("p", preview: false)
        #expect(tabs.preview == nil)
        #expect(tabs.order == ["p"])
    }

    @Test func openingANewNonPreviewGoesToTheEnd() {
        var tabs = ChatTabs<String>()
        _ = tabs.open("a", preview: false)
        _ = tabs.open("b", preview: true, shows: false)
        let cOpen = tabs.open("c", preview: false, shows: false)
        #expect(cOpen == [])
        #expect(tabs.order == ["a", "b", "c"])
        #expect(tabs.new == ["b", "c"])
        #expect(tabs.shown == "a")
    }

    // MARK: Show

    @Test func showingClearsNewAndMovesToTheFrontOfRecency() {
        var tabs = ChatTabs<String>()
        _ = tabs.open("a", preview: false)
        _ = tabs.open("b", preview: false, shows: false)
        _ = tabs.open("c", preview: false, shows: false)
        #expect(tabs.new == ["b", "c"])
        #expect(tabs.recency == ["a"])

        tabs.show("b")
        #expect(tabs.shown == "b")
        #expect(tabs.new == ["c"])
        #expect(tabs.recency == ["b", "a"])

        tabs.show("c")
        #expect(tabs.recency == ["c", "b", "a"])
        #expect(tabs.new.isEmpty)

        tabs.show(nil)
        #expect(tabs.shown == nil)
        #expect(tabs.recency == ["c", "b", "a"])
    }

    @Test func showingATabThatIsNotOpenDoesNothing() {
        let original = tabs(["a"], shown: "a")
        var copy = original
        copy.show("missing")
        #expect(copy == original)
    }

    // MARK: Limit

    @Test func pastTheLimitOpenClosesTheLeastRecentUnprotectedTab() {
        #expect(ChatTabs<String>.limit == 8)
        var tabs = ChatTabs<String>()
        for name in ["a", "b", "c", "d", "e", "f", "g", "h"] {
            _ = tabs.open(name, preview: false)
        }
        #expect(tabs.order.count == 8)
        tabs.show("a")
        // Recency: a, h, g, f, e, d, c, b.
        let closed = tabs.open("i", preview: false)
        #expect(closed == ["b"])
        #expect(tabs.order == ["a", "c", "d", "e", "f", "g", "h", "i"])
        #expect(tabs.shown == "i")
        #expect(!tabs.recency.contains("b"))
    }

    @Test func limitProtectsTheShownBeingOpenedAndProtected() {
        var tabs = ChatTabs<String>()
        for name in ["a", "b", "c", "d", "e", "f", "g", "h"] {
            _ = tabs.open(name, preview: false)
        }
        tabs.show("a")
        // Recency: a, h, g, f, e, d, c, b.
        let closed = tabs.open("i", preview: false, protecting: ["b", "c"])
        #expect(closed == ["d"])
        #expect(!tabs.order.contains("d"))
        #expect(tabs.order.contains("b"))
        #expect(tabs.order.contains("c"))
    }

    @Test func theLimitMayBePassedWhenNothingCanClose() {
        var tabs = tabs(["a", "b", "c", "d", "e", "f", "g", "h"], shown: "a")
        let closed = tabs.open("i", preview: false, protecting: Set(tabs.order))
        #expect(closed.isEmpty)
        #expect(tabs.order.count == 9)
        #expect(tabs.shown == "i")
    }

    // MARK: Close

    @Test func closingTheShownTabShowsTheChatWhenAsked() {
        var tabs = tabs(["a", "b", "c"], shown: "b")
        let closedShown = tabs.close("b", then: .chat)
        #expect(closedShown)
        #expect(tabs.shown == nil)
        #expect(tabs.order == ["a", "c"])
        #expect(!tabs.recency.contains("b"))
        let closedMissing = tabs.close("missing", then: .chat)
        #expect(!closedMissing)
        #expect(tabs.order == ["a", "c"])
    }

    @Test func closingTheShownTabShowsTheNeighbour() {
        var tabs = tabs(["a", "b", "c"], shown: "c")
        let closedLast = tabs.close("c", then: .neighbour)
        #expect(closedLast)
        #expect(tabs.shown == "b", "the tab before it")

        tabs = self.tabs(["a", "b", "c"], shown: "a")
        let closedFirst = tabs.close("a", then: .neighbour)
        #expect(closedFirst)
        #expect(tabs.shown == "b", "else the tab after it")

        tabs = self.tabs(["a"], shown: "a")
        let closedOnly = tabs.close("a", then: .neighbour)
        #expect(closedOnly)
        #expect(tabs.shown == nil, "else the chat")
    }

    @Test func closingANonShownTabLeavesTheShownAlone() {
        var tabs = tabs(["a", "b", "c"], shown: "b")
        tabs.close("a", then: .chat)
        #expect(tabs.shown == "b")
        #expect(tabs.order == ["b", "c"])
        #expect(tabs.recency == ["b"])
    }

    @Test func closingAPreviewClearsThePreview() {
        var tabs = ChatTabs<String>()
        _ = tabs.open("a", preview: false)
        _ = tabs.open("p", preview: true)
        let closedPreview = tabs.close("p", then: .chat)
        #expect(closedPreview)
        #expect(tabs.preview == nil)
        #expect(tabs.order == ["a"])
        #expect(tabs.shown == nil)
    }

    // MARK: Close others and all

    @Test func closeOthersKeepsTheGivenOneAndTheProtected() {
        var tabs = tabs(["a", "b", "c", "d"], shown: "d")
        let closed = tabs.closeOthers(than: "a", protecting: ["c"])
        #expect(Set(closed) == ["b", "d"])
        #expect(tabs.order == ["a", "c"])
        #expect(tabs.shown == "a", "the kept tab takes the screen when the shown one went")
    }

    @Test func closeOthersKeepsTheShownTabWhenItIsKept() {
        var tabs = tabs(["a", "b", "c"], shown: "a")
        let closed = tabs.closeOthers(than: "a")
        #expect(Set(closed) == ["b", "c"])
        #expect(tabs.order == ["a"])
        #expect(tabs.shown == "a")
    }

    @Test func closeAllKeepsProtectedAndShowsTheChatUnlessItWasKept() {
        var tabs = tabs(["a", "b", "c"], shown: "b")
        let closed = tabs.closeAll(protecting: ["c"])
        #expect(Set(closed) == ["a", "b"])
        #expect(tabs.order == ["c"])
        #expect(tabs.shown == nil)

        var kept = self.tabs(["a", "b", "c"], shown: "b")
        kept.closeAll(protecting: ["b"])
        #expect(kept.order == ["b"])
        #expect(kept.shown == "b", "the shown one was kept")
    }

    // MARK: Keep and step

    @Test func keepingTurnsAPreviewIntoATab() {
        var tabs = ChatTabs<String>()
        _ = tabs.open("a", preview: false)
        _ = tabs.open("p", preview: true)
        tabs.keep("p")
        #expect(tabs.preview == nil)
        #expect(tabs.order == ["a", "p"])
        tabs.keep("a")
        #expect(tabs.order == ["a", "p"])
    }

    @Test func steppingWalksChatThenTheOrderAndStopsAtTheEnds() {
        var tabs = tabs(["a", "b", "c"], shown: "c")
        tabs.step(by: -1)
        #expect(tabs.shown == "b")
        tabs.step(by: -1)
        #expect(tabs.shown == "a")
        tabs.step(by: -1)
        #expect(tabs.shown == nil, "chat is the first stop")
        tabs.step(by: -1)
        #expect(tabs.shown == nil, "and the walk stops there")
        tabs.step(by: 1)
        #expect(tabs.shown == "a")
        tabs.step(by: 1)
        #expect(tabs.shown == "b")
        tabs.step(by: 4)
        #expect(tabs.shown == "c", "and stops at the last tab")

        var empty = ChatTabs<String>()
        empty.step(by: 1)
        #expect(empty.shown == nil)
    }

    @Test func steppingRemovesNewAndUpdatesRecency() {
        var tabs = ChatTabs<String>()
        _ = tabs.open("a", preview: false)
        _ = tabs.open("b", preview: false, shows: false)
        #expect(tabs.new == ["b"])
        tabs.step(by: 1)
        #expect(tabs.shown == "b")
        #expect(tabs.new.isEmpty)
        #expect(tabs.recency == ["b", "a"])
        tabs.step(by: -1)
        #expect(tabs.shown == "a")
        #expect(tabs.recency == ["a", "b"])
    }

    // MARK: Memory

    @Test func memoryKeepsAndForgetsTabsByKey() {
        var memory = ChatTabsMemory<Int, String>()
        #expect(ChatTabsMemory<Int, String>.limit == 12)
        let tabs = self.tabs(["a", "b"], shown: "b")
        memory.store(tabs, for: 1)
        #expect(memory.tabs(for: 1) == tabs)
        #expect(memory.tabs(for: 2) == nil)

        var empty = tabs
        empty.closeAll()
        memory.store(empty, for: 1)
        #expect(memory.tabs(for: 1) == nil, "an empty order forgets the key")

        memory.store(tabs, for: 2)
        memory.forget(2)
        #expect(memory.tabs(for: 2) == nil)
    }

    @Test func memoryForgetsTheKeyStoredLongestAgoPastTheLimit() {
        var memory = ChatTabsMemory<Int, String>()
        for key in 1...12 {
            memory.store(tabs(["\(key)"]), for: key)
        }
        memory.store(tabs(["1 again"]), for: 1) // 1 is now the newest
        memory.store(tabs(["13"]), for: 13) // 2 is the oldest
        #expect(memory.tabs(for: 2) == nil)
        #expect(memory.tabs(for: 1)?.order == ["1 again"])
        #expect(memory.tabs(for: 13)?.order == ["13"])
        #expect(memory.tabs(for: 3) != nil)
    }

    @Test func tabsAreSendableWhenTheirContentIs() {
        func requireSendable<T: Sendable>(_: T) {}
        requireSendable(ChatTabs<Int>())
        requireSendable(ChatTabsMemory<Int, Int>())
    }
}
