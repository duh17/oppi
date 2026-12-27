import CoreGraphics
import Testing
@testable import Oppi

/// Fitting a chat's tabs into a width: natural widths when they fit, else one
/// named tab, pictures beside it, and "+N" for the rest.
@Suite("Chat tab strip fit")
@MainActor
struct ChatTabStripFitTests {
    private typealias Tab = ChatTabStripFit.Tab

    private func tab(
        chat: Bool = false,
        shown: Bool = false,
        new: Bool = false,
        name: CGFloat = 120
    ) -> Tab {
        Tab(isChat: chat, isShown: shown, isNew: new, nameWidth: name)
    }

    @Test func naturalWidthsAreCappedAndCountTheirChrome() {
        let tabs = [
            tab(chat: true, name: 200),
            tab(name: 120),
            tab(shown: true, name: 120),
        ]
        let wide = ChatTabStripFit.fit(tabs, room: 2_000, closes: false)
        #expect(wide.widths == [170, 148, 148], "chat has 55, a tab 28, capped at 170")
        #expect(wide.named == [0, 1, 2])
        #expect(wide.hidden == 0)
        #expect(!wide.hiddenHasNew)

        let closed = ChatTabStripFit.fit(tabs, room: 2_000, closes: true)
        #expect(closed.widths == [170, 148, 170], "only the shown non-chat tab gets the 26 for ×")
    }

    @Test func naturalWidthsNeverDropBelowFortyFour() {
        let zero = ChatTabStripFit.fit(
            [tab(chat: false, name: 0), tab(chat: true, name: 0)],
            room: 900,
            closes: false
        )
        #expect(zero.widths == [44, 55], "a zero-width name still leaves a 44 pt tab")

        let ten = ChatTabStripFit.fit(
            [tab(chat: false, name: 10), tab(chat: true, name: 10)],
            room: 900,
            closes: false
        )
        #expect(ten.widths == [44, 65])

        let closeZero = ChatTabStripFit.fit([tab(shown: true, name: 0)], room: 900, closes: true)
        #expect(closeZero.widths == [54])
        let closeTen = ChatTabStripFit.fit([tab(shown: true, name: 10)], room: 900, closes: true)
        #expect(closeTen.widths == [64])
    }

    @Test func room200ChatATabWithAShownKeepsTwoPictures() {
        let tabs = [tab(chat: true), tab(shown: true), tab()]
        let result = ChatTabStripFit.fit(tabs, room: 200, closes: false)
        #expect(result.widths == [44, 112, 44])
        #expect(result.named == [1])
        #expect(result.hidden == 0)
        #expect(!result.hiddenHasNew)
    }

    @Test func room200ChatAndSixHidesFiveBehindTheMoreButton() {
        var tabs = [tab(chat: true)]
        tabs += (0..<6).map { tab(shown: $0 == 3, new: $0 == 4) }
        let result = ChatTabStripFit.fit(tabs, room: 200, closes: false)
        #expect(result.widths[0] == 44)
        #expect(result.widths[4] == 112)
        #expect(result.hidden == 5)
        #expect(result.named == [4])
        #expect(result.widths.compactMap { $0 }.count == 2)
        #expect(result.widths[5] == nil)
        #expect(result.hiddenHasNew, "the hidden new tab shows its dot on +N")
    }

    @Test func room200HiddenHasNoNewWhenEveryNewTabIsVisible() {
        var tabs = [tab(chat: true, new: true)]
        tabs += (0..<6).map { tab(shown: $0 == 3, new: $0 == 3) }
        let result = ChatTabStripFit.fit(tabs, room: 200, closes: false)
        #expect(result.hidden == 5)
        #expect(!result.hiddenHasNew, "the chat and the shown tab are the visible ones")
    }

    @Test func room540ChatAndSixShowsAllSevenWithOneNamed() {
        var tabs = [tab(chat: true)]
        tabs += (0..<6).map { tab(shown: $0 == 2) }
        let result = ChatTabStripFit.fit(tabs, room: 540, closes: false)
        #expect(result.hidden == 0)
        #expect(result.named == [3])
        #expect(result.widths.allSatisfy { $0 != nil })
        #expect(result.widths[3] == 148)
        #expect(result.widths[0] == 44)
        #expect(result.widths[1] == 44)
    }

    @Test func room900ChatAndTwoNamesAll() {
        let tabs = [tab(chat: true), tab(), tab()]
        let result = ChatTabStripFit.fit(tabs, room: 900, closes: false)
        #expect(result.widths == [170, 148, 148])
        #expect(result.named == [0, 1, 2])
        #expect(result.hidden == 0)
        #expect(!result.hiddenHasNew)
    }

    @Test func theChatIsKeptFirstWhenTheOthersMustBeTrimmed() {
        let tabs = [tab(shown: true), tab(chat: true), tab(new: true), tab()]
        let result = ChatTabStripFit.fit(tabs, room: 200, closes: false)
        #expect(result.widths[0] == 112, "the shown one")
        #expect(result.widths[1] == 44, "the chat, though it sits second")
        #expect(result.widths[2] == nil)
        #expect(result.widths[3] == nil)
        #expect(result.hidden == 2)
        #expect(result.hiddenHasNew)
    }

    @Test func smallRoomsStayAtLeastOneTargetAndWithinTheRoom() {
        for room in [CGFloat(180), 200, 260, 320, 390, 540, 760, 900] {
            for count in 1...10 {
                for shownIndex in 0..<count {
                    var tabs = (0..<count).map { index in
                        tab(chat: index == 0, shown: index == shownIndex, name: 160)
                    }
                    if tabs[shownIndex].isShown == false { tabs[shownIndex] = tab(shown: true, name: 160) }
                    let result = ChatTabStripFit.fit(tabs, room: room, closes: true)
                    let widths = result.widths.compactMap { $0 }
                    #expect(widths.allSatisfy { $0 >= 44 }, "widths \(widths) at room \(room)")
                    let more: CGFloat = result.hidden > 0 ? 44 : 0
                    #expect(widths.reduce(0, +) + more <= room, "room \(room), count \(count), shown \(shownIndex)")
                }
            }
        }
    }
}
