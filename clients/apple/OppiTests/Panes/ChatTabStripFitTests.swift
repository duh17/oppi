import CoreGraphics
import Testing
@testable import Oppi

/// Fitting a chat's tabs into a width: natural widths when they fit, else one
/// named tab and pictures beside it; "+" counts the rest.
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
        #expect(wide.widths == [170, 148, 148], "chat has 60, a tab 28, capped at 170")
        #expect(wide.named == [0, 1, 2])
        #expect(wide.hidden == 0)
        #expect(!wide.hiddenHasNew)

        let closed = ChatTabStripFit.fit(tabs, room: 2_000, closes: true)
        #expect(closed.widths == [170, 148, 170], "only the shown non-chat tab gets the 22 for ×")
        #expect(closed.closes)
    }

    @Test func naturalWidthsNeverDropBelowFortyFour() {
        let zero = ChatTabStripFit.fit(
            [tab(chat: false, name: 0), tab(chat: true, name: 0)],
            room: 900,
            closes: false
        )
        #expect(zero.widths == [44, 60], "a zero-width name still leaves a 44 pt tab")

        let ten = ChatTabStripFit.fit(
            [tab(chat: false, name: 10), tab(chat: true, name: 10)],
            room: 900,
            closes: false
        )
        #expect(ten.widths == [44, 70])

        let closeZero = ChatTabStripFit.fit([tab(shown: true, name: 0)], room: 900, closes: true)
        #expect(closeZero.widths == [50])
        let closeTen = ChatTabStripFit.fit([tab(shown: true, name: 10)], room: 900, closes: true)
        #expect(closeTen.widths == [60])
    }

    @Test func room200ChatATabWithAShownKeepsTwoPictures() {
        let tabs = [tab(chat: true), tab(shown: true), tab()]
        let result = ChatTabStripFit.fit(tabs, room: 200, closes: false)
        #expect(result.widths == [44, 112, 44])
        #expect(result.named == [1])
        #expect(result.hidden == 0)
        #expect(!result.hiddenHasNew)
    }

    @Test func room200ChatAndSixLeavesFourWithoutRoom() {
        var tabs = [tab(chat: true)]
        tabs += (0..<6).map { tab(shown: $0 == 3, new: $0 == 4) }
        let result = ChatTabStripFit.fit(tabs, room: 200, closes: false)
        #expect(result.widths[0] == 44)
        #expect(result.widths[4] == 112)
        #expect(result.widths[1] == 44, "the count takes no place of its own")
        #expect(result.hidden == 4)
        #expect(result.named == [4])
        #expect(result.widths.compactMap { $0 }.count == 3)
        #expect(result.widths[5] == nil)
        #expect(result.hiddenHasNew, "the hidden new tab shows its dot on +")
    }

    @Test func room200HiddenHasNoNewWhenEveryNewTabIsVisible() {
        var tabs = [tab(chat: true, new: true)]
        tabs += (0..<6).map { tab(shown: $0 == 3, new: $0 == 3) }
        let result = ChatTabStripFit.fit(tabs, room: 200, closes: false)
        #expect(result.hidden == 4)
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

    @Test func aShortShownNameTakesNoMoreThanItsWidth() {
        let tabs = [tab(chat: true), tab(shown: true, name: 30), tab(), tab()]
        let result = ChatTabStripFit.fit(tabs, room: 270, closes: false)
        #expect(result.widths == [44, 58, 44, 44])
        #expect(result.hidden == 0)
    }

    @Test func aColumnLeavesTheShownNameMoreRoom() {
        let tabs = (0..<6).map { tab(shown: $0 == 2, name: 100) }
        let column = ChatTabStripFit.fit(tabs, room: 290, closes: true)
        #expect(column.widths[2] == 150, "three pictures beside it")
        #expect(column.hidden == 2)
        #expect(column.closes)
    }

    /// A phone 402 points wide leaves the title 202.
    @Test func closeNeverCutsTheShownNameAmongSeveral() {
        let changes: CGFloat = 63
        let three = [tab(chat: true), tab(), tab(shown: true, name: changes)]
        let fits = ChatTabStripFit.fit(three, room: 202, closes: true)
        #expect(fits.closes)
        #expect(fits.widths == [44, 44, changes + 28 + 22])

        // Every room and name: the name is as wide with × as it would be without.
        for room in stride(from: CGFloat(140), through: 460, by: 1) {
            for name in stride(from: CGFloat(20), through: 180, by: 8) {
                let tabs = [tab(chat: true), tab(name: 40), tab(shown: true, name: name), tab(name: 40)]
                let result = ChatTabStripFit.fit(tabs, room: room, closes: true)
                guard result.closes, let width = result.widths[2] else { continue }
                #expect(width - 22 >= min(170, name + 28), "name \(name) in \(room)")
            }
        }

        let long = [tab(chat: true), tab(), tab(shown: true, name: 85)]
        let cut = ChatTabStripFit.fit(long, room: 202, closes: true)
        #expect(!cut.closes, "the name wins")
        #expect(cut.widths == [44, 44, 113])
    }

    @Test func aViewOpenAloneAlwaysCloses() {
        let tabs = [tab(chat: true), tab(shown: true, name: 160)]
        let result = ChatTabStripFit.fit(tabs, room: 202, closes: true)
        #expect(result.closes)
        #expect(result.widths == [44, 158])
        #expect(!ChatTabStripFit.fit([tab(chat: true, shown: true), tab()], room: 202, closes: true).closes)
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
        let tabs = [tab(shown: true), tab(), tab(chat: true), tab(), tab(new: true)]
        let result = ChatTabStripFit.fit(tabs, room: 200, closes: false)
        #expect(result.widths[0] == 112, "the shown one")
        #expect(result.widths[1] == 44)
        #expect(result.widths[2] == 44, "the chat, though it sits third")
        #expect(result.widths[3] == nil)
        #expect(result.widths[4] == nil)
        #expect(result.hidden == 2)
        #expect(result.hiddenHasNew)
    }

    @Test func aLoneTabMayNameItselfInFull() {
        let chat = tab(chat: true, shown: true, name: 220)
        #expect(ChatTabStripFit.fit([chat], room: 400, closes: true).widths == [280])
        #expect(ChatTabStripFit.fit([chat], room: 214, closes: true).widths == [214])
        #expect(ChatTabStripFit.fit([chat, tab()], room: 400, closes: true).widths == [170, 148])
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
                    #expect(widths.reduce(0, +) <= room, "room \(room), count \(count), shown \(shownIndex)")
                }
            }
        }
    }
}
