import Foundation
import GhosttyVt
import Testing
import UIKit
@testable import Oppi

@Suite("SSH terminal touch", .serialized)
@MainActor
struct SSHTerminalTouchTests {
    @Test func altScrollIsAltScreenWithoutMouseWhenMode1007IsOn() {
        struct Row {
            let alt: Bool
            let mouse: Bool
            let mode: Bool
            let expected: SSHTerminalScrollAction
        }
        let cases = [
            Row(alt: false, mouse: false, mode: false, expected: .history),
            Row(alt: false, mouse: false, mode: true, expected: .history),
            Row(alt: false, mouse: true, mode: false, expected: .mouseWheel),
            Row(alt: false, mouse: true, mode: true, expected: .mouseWheel),
            Row(alt: true, mouse: false, mode: false, expected: .history),
            Row(alt: true, mouse: false, mode: true, expected: .alternateKeys),
            Row(alt: true, mouse: true, mode: false, expected: .mouseWheel),
            Row(alt: true, mouse: true, mode: true, expected: .mouseWheel),
        ]
        for item in cases {
            #expect(
                SSHTerminalScrollAction.resolve(
                    altScreen: item.alt, mouseReporting: item.mouse, alternateScroll: item.mode
                ) == item.expected,
                "alt=\(item.alt) mouse=\(item.mouse) 1007=\(item.mode)"
            )
        }
    }

    @Test func longPressDragIsMouseOnlyWhileTheAppReports() {
        #expect(SSHTerminalDragTarget.resolve(mouseReporting: false) == .selection)
        #expect(SSHTerminalDragTarget.resolve(mouseReporting: true) == .mouse)
        // The hold menu's Select Text: the next drag selects here, even in a program that takes the mouse.
        #expect(SSHTerminalDragTarget.resolve(mouseReporting: true, selectsText: true) == .selection)
    }

    @Test func appStepsLandWithinHalfAStepOfTheFingerAndIgnoreAWobble() {
        let notch: CGFloat = 3 * 17
        let hysteresis = SSHTerminalStepQuantizer.hysteresis
        var wheel = SSHTerminalStepQuantizer()
        // Finger down (positive travel) is wheel-up (negative steps). The
        // first notch comes past half a notch, not after a whole one.
        #expect(wheel.steps(travel: notch / 2 + hysteresis - 1, step: notch) == 0)
        #expect(wheel.steps(travel: 2, step: notch) == -1)
        // Every later notch is one notch of travel apart.
        #expect(wheel.steps(travel: notch - 2, step: notch) == 0)
        #expect(wheel.steps(travel: 2, step: notch) == -1)
        // Backing off less than twice the hysteresis sends nothing back.
        #expect(wheel.steps(travel: -(2 * hysteresis - 1), step: notch) == 0)
        #expect(wheel.steps(travel: -2, step: notch) == 1)

        // Over a slow drag the remote's line count stays within half a step
        // (plus hysteresis) of the finger, for one-row arrows as well.
        for step in [17, notch] as [CGFloat] {
            var quantizer = SSHTerminalStepQuantizer()
            var sent = 0
            var finger: CGFloat = 0
            for _ in 0..<400 {
                finger += 1.3
                sent += quantizer.steps(travel: 1.3, step: step)
                #expect(abs(finger + CGFloat(sent) * step) <= step / 2 + hysteresis + 1.3)
            }
        }
    }

    @Test func historyDrawsAtTheScrollOffsetToTheDevicePixel() {
        let cell: CGFloat = 17.2
        let maxOffset = cell * 200
        for scale in [2, 3] as [CGFloat] {
            // A slow drag from the live end: every offset is drawn where the
            // scroll view is, so content moves 1:1 and never steps a row.
            for tenths in 0..<600 {
                let offset = maxOffset - CGFloat(tenths) / 10
                let position = SSHTerminalHistoryPosition.resolve(
                    offset: offset, maxOffset: maxOffset, lastRow: 200, cellHeight: cell, scale: scale
                )
                let drawn = CGFloat(position.row) * cell + CGFloat(position.shiftPixels) / scale
                #expect(abs(drawn - offset) <= 0.5 / scale + 0.0001, "offset \(offset) drawn at \(drawn)")
                #expect(position.bounce == 0)
            }
        }
        let first = SSHTerminalHistoryPosition.resolve(
            offset: maxOffset - 1, maxOffset: maxOffset, lastRow: 200, cellHeight: cell, scale: 3
        )
        #expect(first.row == 199, "the row above the live screen shows on the first point of travel")
        let live = SSHTerminalHistoryPosition.resolve(
            offset: maxOffset + 8, maxOffset: maxOffset, lastRow: 200, cellHeight: cell, scale: 3
        )
        #expect(live == .init(row: 200, shiftPixels: 0, bounce: -8), "past the live end only the rubber band moves")
        let top = SSHTerminalHistoryPosition.resolve(
            offset: -5, maxOffset: maxOffset, lastRow: 200, cellHeight: cell, scale: 3
        )
        #expect(top == .init(row: 0, shiftPixels: 0, bounce: 5))
    }

    @Test func appScrollOffsetDeltaMatchesPanFingerTravelAndWheelSteps() {
        let cell: CGFloat = 17
        let travel = SSHTerminalAppScrollTranslation.fingerTravel(
            previousOffset: 400, currentOffset: 400 - 3 * cell
        )
        #expect(travel == 3 * cell, "finger down decreases offset")
        var wheel = SSHTerminalStepQuantizer()
        #expect(wheel.steps(travel: travel, step: 3 * cell) == -1)

        var fling = SSHTerminalStepQuantizer()
        var total = 0
        var offset: CGFloat = 800
        // Decelerating offsets like a native fling (offset falling toward 0).
        for delta in [50, 30, 18, 10, 6, 3, 1] as [CGFloat] {
            let next = offset - delta
            total += fling.steps(
                travel: SSHTerminalAppScrollTranslation.fingerTravel(
                    previousOffset: offset, currentOffset: next
                ),
                step: 3 * cell
            )
            offset = next
        }
        #expect(total < 0, "a downward fling keeps emitting wheel-up steps")
        #expect(abs(total) >= 2, "the fling spans more than one notch")
    }

    @Test func scrollCoalescingConcatenatesOneWrite() {
        #expect(SSHTerminalScrollCoalescing.encodeRepeated(0) { Data([1]) } == Data())
        #expect(SSHTerminalScrollCoalescing.encodeRepeated(3) { Data([0x1B, 0x4D]) } == Data([0x1B, 0x4D, 0x1B, 0x4D, 0x1B, 0x4D]))
    }

    @Test func mode1007DefaultsOnAndFollowsGhosttyAltScrollRules() throws {
        var sent = Data()
        let engine = try SSHTerminalEngine(geometry: .init(columns: 20, rows: 8)) { sent.append($0) }
        #expect(engine.alternateScroll)
        #expect(!engine.alternateScreen)
        #expect(engine.scrollAction == .history)

        engine.receive(Data("\u{1b}[?1049h".utf8))
        #expect(engine.alternateScreen)
        #expect(engine.scrollAction == .alternateKeys)

        engine.receive(Data("\u{1b}[?1007l".utf8))
        #expect(!engine.alternateScroll)
        #expect(engine.scrollAction == .history)

        engine.receive(Data("\u{1b}[?1007h\u{1b}[?1000h\u{1b}[?1006h".utf8))
        #expect(engine.mouseTracking)
        #expect(engine.scrollAction == .mouseWheel)

        engine.receive(Data("\u{1b}[?1000l".utf8))
        #expect(engine.scrollAction == .alternateKeys)
        #expect(sent.isEmpty)
    }

    @Test func libghosttyWordSelectionKeepsAPathTogether() throws {
        var sent = Data()
        let engine = try SSHTerminalEngine(geometry: .init(columns: 40, rows: 3)) { sent.append($0) }
        engine.receive(Data("see /usr/local/bin/thing now".utf8))
        let path = try #require(engine.selectWord(column: 10, row: 0))
        #expect(path.text == "/usr/local/bin/thing")
        #expect(!path.spans.isEmpty)
        let word = try #require(engine.selectWord(column: 1, row: 0))
        #expect(word.text == "see")
        #expect(sent.isEmpty)
    }

    @Test func libghosttyWordSelectionKeepsAURLTogether() throws {
        var sent = Data()
        let engine = try SSHTerminalEngine(geometry: .init(columns: 80, rows: 2)) { sent.append($0) }
        engine.receive(Data("go https://example.com/a/b?x=1 now".utf8))
        let url = try #require(engine.selectWord(column: 10, row: 0))
        #expect(url.text == "https://example.com/a/b?x=1")
        let word = try #require(engine.selectWord(column: 1, row: 0))
        #expect(word.text == "go")
        #expect(sent.isEmpty)
    }

    @Test func longPressDragSelectsARangeWithoutWritingTheHost() throws {
        var sent = Data()
        let engine = try SSHTerminalEngine(geometry: .init(columns: 20, rows: 3, cellWidth: 8, cellHeight: 16)) {
            sent.append($0)
        }
        engine.receive(Data("alpha beta".utf8))
        // Ghostty includes a cell only once the drag is past that cell's
        // midpoint, so land past the last letter of "beta".
        engine.beginSelection(column: 0, row: 0, surfacePoint: CGPoint(x: 1, y: 8))
        let snapshot = try #require(engine.dragSelection(column: 9, row: 0, surfacePoint: CGPoint(x: 79, y: 8)))
        #expect(snapshot.text == "alpha beta")
        engine.endSelection(column: 9, row: 0)
        #expect(sent.isEmpty)
    }

    @Test func mouseReportingEncodesPressMotionReleaseNotSelection() throws {
        let engine = try SSHTerminalEngine(geometry: .init(columns: 20, rows: 10)) { _ in }
        #expect(engine.mouse(.press, column: 3, row: 2).isEmpty)
        engine.receive(Data("\u{1b}[?1000h\u{1b}[?1002h\u{1b}[?1006h".utf8))
        #expect(engine.mouse(.press, column: 3, row: 2) == Data("\u{1b}[<0;4;3M".utf8))
        #expect(engine.mouse(.motion, column: 4, row: 3) == Data("\u{1b}[<32;5;4M".utf8))
        #expect(engine.mouse(.release, column: 4, row: 3) == Data("\u{1b}[<0;5;4m".utf8))
        #expect(SSHTerminalDragTarget.resolve(mouseReporting: engine.mouseTracking) == .mouse)
    }

    @Test func localCopyIgnoresTheRemoteClipboardGate() throws {
        let channel = try SSHTerminalChannel()
        // Not opened, not viewed: OSC 52 would be dropped.
        UIPasteboard.general.string = "local-only"
        channel.copyLocalSelection("/usr/local/bin/thing")
        #expect(UIPasteboard.general.string == "/usr/local/bin/thing")
        #expect(channel.copies == 1)
        #expect(channel.lastCopyLength == "/usr/local/bin/thing".count)
    }

    @Test func scrollToRowPinsFollowingAtTheLiveEnd() throws {
        let engine = try SSHTerminalEngine(geometry: .init(columns: 10, rows: 2)) { _ in }
        engine.receive(Data("one\r\ntwo\r\nthree\r\nfour".utf8))
        engine.scrollToRow(0)
        #expect(!engine.following)
        let top = engine.frame().rows[0].map(\.text).joined()
        engine.backToLive()
        #expect(engine.following)
        #expect(engine.frame().rows[0].map(\.text).joined() != top)
        let bar = engine.scrollbar
        #expect(bar.len == 2)
        #expect(bar.total >= bar.len)
    }

    @Test func secondTapCopiesTheTap1SnapshotAndSkipsTheTapAction() {
        var sequence = SSHTerminalTapSequence()
        let first = SSHTerminalSelectionSnapshot(
            text: "/usr/local/bin/thing",
            spans: [SSHTerminalSelectionSpan(row: 0, startColumn: 4, endColumn: 22)]
        )
        let later = SSHTerminalSelectionSnapshot(
            text: "other",
            spans: [SSHTerminalSelectionSpan(row: 3, startColumn: 0, endColumn: 4)]
        )
        #expect(sequence.recognize(location: CGPoint(x: 40, y: 8), time: 1, snapshot: first) == .firstTap)
        #expect(sequence.pendingSnapshot?.text == first.text)
        #expect(sequence.recognize(location: CGPoint(x: 42, y: 9), time: 1.12, snapshot: later) == .secondTap)
        #expect(sequence.takePendingSnapshot()?.text == first.text)
        #expect(sequence.pendingSnapshot == nil)
        #expect(sequence.recognize(location: CGPoint(x: 40, y: 8), time: 2, snapshot: later) == .firstTap)
    }

    /// Typing starts from the bottom bar's buttons, never from a tap: a tap
    /// while reading leaves the keyboard down, and a double-tap still copies.
    @Test func aTapLeavesTheKeyboardDownAndADoubleTapCopiesTheWord() throws {
        let channel = try SSHTerminalChannel()
        UIPasteboard.general.string = ""
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { _ in })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        channel.engine.receive(Data("see /usr/local/bin/thing now".utf8))
        let point = try mounted.point(column: 10, row: 0)
        grid.handleTap(at: point, now: 10)
        #expect(!grid.isFirstResponder, "a tap does not raise the keyboard")
        grid.handleTap(at: point, now: 10.1)
        #expect(!grid.isFirstResponder)
        #expect(UIPasteboard.general.string == "/usr/local/bin/thing")
    }

    /// With the keyboard up, tap 1 hides it only after the double-tap window,
    /// so a double-tap copies the tap-1 word and the keyboard stays.
    @Test func aDoubleTapWithTheKeyboardUpKeepsItAndCopiesTheTap1Word() async throws {
        let channel = try SSHTerminalChannel()
        UIPasteboard.general.string = ""
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { _ in })
        grid.waitsOutDoubleTapWindow = {}
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        channel.engine.receive(Data("see /usr/local/bin/thing now".utf8))
        let point = try mounted.point(column: 10, row: 0)
        var hidden = false
        grid.keyboardDismissed = { hidden = true }
        #expect(grid.becomeFirstResponder())
        grid.handleTap(at: point, now: 10)
        grid.handleTap(at: point, now: 10.1)
        // Read before anything suspends: suites running beside this one write the general
        // pasteboard too, and could during the wait below.
        #expect(UIPasteboard.general.string == "/usr/local/bin/thing")
        // Tap 1's hide would run as soon as the main actor gets to it, and each task runs to its end in
        // one turn: two yields run any that survived the second tap.
        for _ in 0..<2 { await Task.yield() }
        // The grid's own hide, not `isFirstResponder`: another suite's resign can take that.
        #expect(!hidden, "tap 2 must not let tap 1 hide the keyboard")
    }

    /// A hold dragged from the middle of `b` to the middle of the space after
    /// "beta" selects "beta" past the grid's side padding. libghostty keeps an
    /// end cell by where in that cell the finger is, so it must get the point
    /// measured from column 0, not from the view's edge.
    @Test func aHoldDragBetweenCellMiddlesSelectsThoseCells() async throws {
        let channel = try SSHTerminalChannel()
        UIPasteboard.general.string = ""
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { _ in })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        try await mounted.sized()
        channel.engine.receive(Data("alpha beta gamma".utf8))
        try mounted.holdDrag(from: mounted.point(column: 6, row: 0), to: mounted.point(column: 10, row: 0))
        let menu = try #require(grid.editMenuInteraction(
            UIEditMenuInteraction(delegate: nil),
            menuFor: UIEditMenuConfiguration(identifier: nil, sourcePoint: .zero),
            suggestedActions: []
        ))
        let copy = try #require(menu.children.compactMap { $0 as? UIAction }.first { $0.title == "Copy" })
        copy.performWithSender(nil, target: nil)
        #expect(UIPasteboard.general.string == "beta")
    }

    @Test func followChromeHidesTheButtonWithoutWritingFollowOutsideHistory() {
        #expect(SSHTerminalFollowChrome.showsBackToLive(scrollAction: .history, following: false))
        #expect(!SSHTerminalFollowChrome.showsBackToLive(scrollAction: .history, following: true))
        #expect(!SSHTerminalFollowChrome.showsBackToLive(scrollAction: .alternateKeys, following: false))
        #expect(!SSHTerminalFollowChrome.showsBackToLive(scrollAction: .mouseWheel, following: false))
    }

    @Test func backToLiveFollowSurvivesLessAndASecondFlick() throws {
        let channel = try SSHTerminalChannel()
        var reports: [Bool] = []
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { reports.append($0) })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        let engine = channel.engine
        engine.receive(Data((1...120).map { "line \($0)\r\n" }.joined().utf8))
        engine.scrollToRow(0)
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        #expect(!engine.following)
        #expect(reports.last == false, "detach shows Back to Live")

        engine.receive(Data("\u{1b}[?1049h".utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        #expect(engine.scrollAction == .alternateKeys)
        #expect(!engine.following, "less must not write follow state")
        #expect(reports.last == true, "less hides the button")

        if let scroll = grid.subviews.compactMap({ $0 as? UIScrollView }).first {
            grid.scrollViewDidScroll(scroll)
            grid.scrollViewDidEndDecelerating(scroll)
        }
        #expect(!engine.following, "alt-screen scroll callbacks must not mark following")

        engine.receive(Data("\u{1b}[?1049l".utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        #expect(engine.scrollAction == .history)
        #expect(!engine.following)
        #expect(reports.last == false, "quit less keeps Back to Live")

        grid.backToLive()
        #expect(engine.following)
        #expect(reports.last == true)

        engine.scrollToRow(0)
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        #expect(!engine.following)
        #expect(reports.last == false, "flick after Back to Live shows the button again")
    }

    @Test func historyContentHeightReachesLiveWithAFractionalRow() {
        let cell: CGFloat = 17
        let bounds: CGFloat = 24 * cell + 8.5
        let height = SSHTerminalHistoryLayout.contentHeight(
            boundsHeight: bounds, totalRows: 100, viewportRows: 24, cellHeight: cell
        )
        #expect(height - bounds == (100 - 24) * cell)
    }

    @Test func historyScrollRangeReachesLiveWithAFractionalGridHeight() throws {
        let channel = try SSHTerminalChannel()
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { _ in })
        let mounted = try MountedTouchGrid(grid, height: 24 * 17 + 8.5)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        channel.engine.receive(Data((1...80).map { "row \($0)\r\n" }.joined().utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        let bar = channel.engine.scrollbar
        let cellHeight = grid.cellSize.height
        let extra = CGFloat(max(0, Int(bar.total) - Int(bar.len)))
        #expect(extra > 0)
        #expect(scroll.contentSize.height > 0)
        let expected = SSHTerminalHistoryLayout.contentHeight(
            boundsHeight: scroll.bounds.height,
            totalRows: Int(bar.total),
            viewportRows: Int(bar.len),
            cellHeight: cellHeight
        )
        #expect(abs(scroll.contentSize.height - expected) < 0.6)
    }

    @Test func historyRestingBetweenRowsStaysUntilTheViewportMoves() throws {
        let channel = try SSHTerminalChannel()
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { _ in })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        let engine = channel.engine
        engine.receive(Data((1...300).map { "line \($0)\r\n" }.joined().utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        let cell = grid.cellSize.height

        // A fling that came to rest 5 pt into row 120.
        engine.scrollToRow(120)
        scroll.contentOffset = CGPoint(x: 0, y: 120 * cell + 5)
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        #expect(abs(scroll.contentOffset.y - (120 * cell + 5)) < 0.01, "the frame sync must not snap a rest to a row")
        #expect(engine.scrollbar.offset == 120)

        engine.backToLive()
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let bar = engine.scrollbar
        #expect(abs(scroll.contentOffset.y - CGFloat(bar.offset) * cell) < 0.01, "Back to Live lands on the live row")
    }

    // The history touch tests below drive the grid the way UIKit does: finger
    // moves before the pan starts (`leadHistory`), the pan's delegate
    // callbacks, and a lift without a pan (`endHistoryLead`). The pan can end
    // before UIScrollView moves content, so no drag `didScroll` arrives.

    @Test func aDragLiftedBeforeTheScrollViewMovedLeavesHistoryUsable() throws {
        let channel = try SSHTerminalChannel()
        var reports: [Bool] = []
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { reports.append($0) })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        let engine = channel.engine
        engine.receive(Data((1...300).map { "line \($0)\r\n" }.joined().utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        let cell = grid.cellSize
        let live = scroll.contentOffset.y

        // A nudge just past the pan threshold, lifted at once.
        grid.leadHistory(fingerTravel: cell.height)
        grid.scrollViewWillBeginDragging(scroll)
        grid.scrollViewDidEndDragging(scroll, willDecelerate: false)
        let shown = live - (cell.height - SSHTerminalHistoryFingerLead.deadZone)
        #expect(abs(scroll.contentOffset.y - shown) < 0.5, "history rests where the finger left it")
        #expect(!engine.following)
        #expect(reports.last == false)

        engine.receive(Data((301...340).map { "line \($0)\r\n" }.joined().utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let bar = engine.scrollbar
        let grown = SSHTerminalHistoryLayout.contentHeight(
            boundsHeight: scroll.bounds.height, totalRows: Int(bar.total),
            viewportRows: Int(bar.len), cellHeight: cell.height
        )
        #expect(abs(scroll.contentSize.height - grown) < 0.6, "output still grows history")

        grid.backToLive()
        #expect(engine.following)
        #expect(reports.last == true)
        #expect(abs(scroll.contentOffset.y - (scroll.contentSize.height - scroll.bounds.height)) < 0.5)
        // A double tap at the bottom edge of the top row copies that row.
        let top = try #require(engine.selectWord(column: 5, row: 0))
        UIPasteboard.general.string = ""
        let point = CGPoint(x: (5 + 0.5) * cell.width, y: cell.height - 1)
        grid.handleTap(at: point, now: 10)
        grid.handleTap(at: point, now: 10.1)
        #expect(UIPasteboard.general.string == top.text)
    }

    @Test func aTapAfterAFlickIntoHistoryStaysInHistory() throws {
        let channel = try SSHTerminalChannel()
        var reports: [Bool] = []
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { reports.append($0) })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        let engine = channel.engine
        engine.receive(Data((1...300).map { "line \($0)\r\n" }.joined().utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        let cell = grid.cellSize.height
        let live = scroll.contentOffset.y

        // A flick whose next event after the pan starts is the lift.
        grid.leadHistory(fingerTravel: cell)
        grid.scrollViewWillBeginDragging(scroll)
        grid.scrollViewDidEndDragging(scroll, willDecelerate: true)
        let shown = live - (cell - SSHTerminalHistoryFingerLead.deadZone)
        #expect(abs(scroll.contentOffset.y - shown) < 0.5, "the coast starts where the text is")
        grid.scrollViewDidEndDecelerating(scroll)
        #expect(!engine.following)

        grid.endHistoryLead()
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        #expect(!engine.following, "a tap must not go back to live")
        #expect(reports.last == false)
    }

    @Test func fingerDriftAtLiveNeverShowsBackToLive() throws {
        let channel = try SSHTerminalChannel()
        var reports: [Bool] = []
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { reports.append($0) })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        let engine = channel.engine
        engine.receive(Data((1...300).map { "line \($0)\r\n" }.joined().utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        let live = scroll.contentOffset.y

        grid.leadHistory(fingerTravel: 6)
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        grid.endHistoryLead()
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        #expect(!reports.contains(false), "a tap that drifts must not flash Back to Live: \(reports)")
        #expect(engine.following)
        #expect(abs(scroll.contentOffset.y - live) < 0.5)
    }

    @Test func aDragReleasedWithinHalfARowOfTheBottomIsLive() throws {
        let channel = try SSHTerminalChannel()
        var reports: [Bool] = []
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { reports.append($0) })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        let engine = channel.engine
        engine.receive(Data((1...300).map { "line \($0)\r\n" }.joined().utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        let cell = grid.cellSize.height
        let live = scroll.contentOffset.y

        grid.leadHistory(fingerTravel: SSHTerminalHistoryFingerLead.deadZone + cell / 2 - 1)
        grid.scrollViewWillBeginDragging(scroll)
        grid.scrollViewDidEndDragging(scroll, willDecelerate: false)
        #expect(engine.following)
        #expect(reports.last != false)
        #expect(abs(scroll.contentOffset.y - live) < 0.5)
    }

    @Test func aTapOnTheStripBelowTheLastRowCopiesTheRowDrawnThere() throws {
        let channel = try SSHTerminalChannel()
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { _ in })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        let engine = channel.engine
        engine.receive(Data((1...300).map { "line \($0)\r\n" }.joined().utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        let cell = grid.cellSize

        // History resting 5 pt into the row whose top line is "line 121".
        engine.scrollToRow(120)
        scroll.contentOffset = CGPoint(x: 0, y: 120 * cell.height + 5)
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let rows = Int(engine.scrollbar.len)
        UIPasteboard.general.string = ""
        let point = CGPoint(x: (5 + 0.5) * cell.width, y: CGFloat(rows) * cell.height - 4)
        grid.handleTap(at: point, now: 10)
        grid.handleTap(at: point, now: 10.1)
        #expect(UIPasteboard.general.string == "\(121 + rows)")
    }

    @Test func longPressTapIgnoreClearsWhenTheTapFailedOrTheNextTouchBegins() {
        var ignore = SSHTerminalTapIgnore()
        ignore.arm()
        let first = ignore.consumeTap()
        let second = ignore.consumeTap()
        #expect(first)
        #expect(!second)

        ignore.arm()
        ignore.longPressEnded(tapFailed: true)
        let afterFailedTap = ignore.consumeTap()
        #expect(!afterFailedTap, "failed tap recognizer clears the sticky ignore")

        ignore.arm()
        ignore.longPressEnded(tapFailed: false)
        let lateTap = ignore.consumeTap()
        #expect(lateTap, "a late tap from the same press is still eaten")

        ignore.arm()
        ignore.touchBegan()
        let afterNextTouch = ignore.consumeTap()
        #expect(!afterNextTouch, "the next touch begin must not eat that tap")
    }

    @Test func localCopyClipsOnAUTF8Boundary() {
        #expect(SSHTerminalCopyLimit.clip("héllo", maxBytes: 1) == "h")
        #expect(SSHTerminalCopyLimit.clip("héllo", maxBytes: 2) == "h")
        #expect(SSHTerminalCopyLimit.clip("héllo", maxBytes: 3) == "hé")
        #expect(SSHTerminalCopyLimit.clip("é", maxBytes: 1).isEmpty)
        let over = String(repeating: "é", count: 8)
        let clipped = SSHTerminalCopyLimit.clip(over, maxBytes: 9)
        #expect(clipped.utf8.count == 8)
        #expect(clipped == String(repeating: "é", count: 4))
    }

    @Test func wordCopyDropsOneTrailingColonUnlessPortOrIPv6() throws {
        #expect(SSHTerminalWordCopy.normalize("src/x.swift:42:") == "src/x.swift:42")
        #expect(SSHTerminalWordCopy.normalize("error:") == "error")
        #expect(SSHTerminalWordCopy.normalize("https://example.com:8080") == "https://example.com:8080")
        #expect(SSHTerminalWordCopy.normalize("https://example.com:8080:") == "https://example.com:8080:")
        #expect(SSHTerminalWordCopy.normalize("fe80::") == "fe80::")
        #expect(SSHTerminalWordCopy.normalize("2001:db8::1") == "2001:db8::1")

        var sent = Data()
        let engine = try SSHTerminalEngine(geometry: .init(columns: 40, rows: 2)) { sent.append($0) }
        engine.receive(Data("src/x.swift:42:".utf8))
        let path = try #require(engine.selectWord(column: 2, row: 0))
        #expect(path.text == "src/x.swift:42")
        engine.receive(Data("\r\nerror:".utf8))
        let label = try #require(engine.selectWord(column: 1, row: 1))
        #expect(label.text == "error")
        #expect(sent.isEmpty)
    }

    @Test func modeSwitchDropsOldOffsetAsTravel() {
        var acc = SSHTerminalAppScrollAccumulator()
        acc.lastOffset = 0
        let cell: CGFloat = 17
        acc.consume(offset: 5000, cellHeight: cell, action: .alternateKeys, wheelCell: nil)
        #expect(acc.pendingAltRows != 0, "a stale history offset would inject arrows")
        acc.reseed(offset: 400)
        #expect(acc.takeFlush(action: .alternateKeys).altRows == 0)
        acc.consume(offset: 400, cellHeight: cell, action: .alternateKeys, wheelCell: nil)
        #expect(acc.takeFlush(action: .alternateKeys).altRows == 0)

        acc.lastOffset = 0
        acc.consume(offset: 5000, cellHeight: cell, action: .mouseWheel, wheelCell: (4, 4))
        #expect(acc.pendingWheelSteps != 0)
        acc.reseed(offset: 400)
        #expect(acc.takeFlush(action: .mouseWheel).wheelSteps == 0)
    }

    @Test func flushDropsQueuedStepsWhenTheActionChanged() {
        var acc = SSHTerminalAppScrollAccumulator()
        acc.pendingAltRows = 40
        acc.pendingWheelSteps = -12
        acc.pendingWheelCell = (column: 3, row: 5)
        let asHistory = acc.takeFlush(action: .history)
        #expect(asHistory.altRows == 0)
        #expect(asHistory.wheelSteps == 0)

        acc.pendingAltRows = 40
        acc.pendingWheelSteps = -12
        acc.pendingWheelCell = (column: 3, row: 5)
        let asWheel = acc.takeFlush(action: .mouseWheel)
        #expect(asWheel.wheelSteps == -12)
        #expect(asWheel.altRows == 0)
        #expect(asWheel.wheelCell.column == 3)
        #expect(asWheel.wheelCell.row == 5)

        acc.pendingAltRows = 7
        acc.pendingWheelSteps = 4
        let asAlt = acc.takeFlush(action: .alternateKeys)
        #expect(asAlt.altRows == 7)
        #expect(asAlt.wheelSteps == 0)
    }

    @Test func wheelCellSticksThroughDeceleration() {
        var acc = SSHTerminalAppScrollAccumulator()
        acc.lastOffset = 800
        acc.consume(offset: 749, cellHeight: 17, action: .mouseWheel, wheelCell: (1, 2))
        acc.consume(offset: 700, cellHeight: 17, action: .mouseWheel, wheelCell: nil)
        #expect(acc.pendingWheelCell?.column == 1)
        #expect(acc.pendingWheelCell?.row == 2)
        let flush = acc.takeFlush(action: .mouseWheel)
        #expect(flush.wheelCell.column == 1)
        #expect(flush.wheelCell.row == 2)
    }

    @Test func touchDownClearsQueuedFlingSteps() {
        var acc = SSHTerminalAppScrollAccumulator()
        acc.pendingWheelSteps = 4
        acc.pendingAltRows = -3
        acc.cancelQueuedSteps()
        #expect(acc.takeFlush(action: .mouseWheel).wheelSteps == 0)
        acc.pendingAltRows = -3
        acc.cancelQueuedSteps()
        #expect(acc.takeFlush(action: .alternateKeys).altRows == 0)
    }

    @Test func panSlopSeedsUncountedFingerTravel() {
        #expect(
            SSHTerminalAppScrollSlop.uncountedTravel(
                panTranslationY: 10, firstTouchY: 20, panLocationY: 30
            ) == 10
        )
        #expect(
            SSHTerminalAppScrollSlop.uncountedTravel(
                panTranslationY: 0, firstTouchY: 20, panLocationY: 32
            ) == 12
        )
        #expect(
            SSHTerminalAppScrollSlop.uncountedTravel(
                panTranslationY: 0, firstTouchY: nil, panLocationY: 32
            ) == 0
        )
        let cell: CGFloat = 17
        var acc = SSHTerminalAppScrollAccumulator()
        let offset: CGFloat = 400
        let slop = SSHTerminalAppScrollSlop.uncountedTravel(
            panTranslationY: 10, firstTouchY: nil, panLocationY: 0
        )
        acc.reseed(offset: offset + slop)
        acc.consume(offset: offset - 41, cellHeight: cell, action: .alternateKeys, wheelCell: nil)
        #expect(
            acc.takeFlush(action: .alternateKeys).altRows == -3,
            "10 pt slop plus 41 pt tracked is three rows, not two"
        )
    }

    @Test func modeChangeDuringDragDoesNotEmitInTheNewMode() throws {
        let channel = try SSHTerminalChannel()
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { _ in })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        let engine = channel.engine
        engine.receive(Data((1...300).map { "line \($0)\r\n" }.joined().utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        let began = scroll.contentOffset.y
        #expect(began > 200, "live history offset must be large enough to inject")
        #expect(channel.inputNotice.isEmpty)

        grid.scrollViewWillBeginDragging(scroll)
        scroll.setContentOffset(CGPoint(x: 0, y: began - 80), animated: false)
        grid.scrollViewDidScroll(scroll)

        engine.receive(Data("\u{1b}[?1000h\u{1b}[?1006h".utf8))
        #expect(engine.scrollAction == .mouseWheel)
        grid.scrollViewDidScroll(scroll)

        // UIScrollView can write the drag-began offset back after a mode
        // switch, then keep applying the same finger. That delta must not
        // become wheel steps; the next touch starts fresh.
        scroll.setContentOffset(CGPoint(x: 0, y: began), animated: false)
        grid.scrollViewDidScroll(scroll)
        scroll.setContentOffset(CGPoint(x: 0, y: max(0, began - 240)), animated: false)
        grid.scrollViewDidScroll(scroll)
        grid.scrollViewDidEndDragging(scroll, willDecelerate: false)
        #expect(
            !channel.inputNotice.contains("Not sent"),
            "a drag that crosses a mode change must not emit wheel steps: \(channel.inputNotice)"
        )
    }

    @Test func historyFlingDoesNotBecomeKeysWhenTheRemoteEntersAltOrMouse() throws {
        let channel = try SSHTerminalChannel()
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { _ in })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        let engine = channel.engine
        engine.receive(Data((1...300).map { "line \($0)\r\n" }.joined().utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        #expect(scroll.contentOffset.y > 200, "live history offset must be large enough to inject")
        let liveOffset = engine.scrollbar.offset
        #expect(channel.inputNotice.isEmpty)

        engine.receive(Data("\u{1b}[?1049h".utf8))
        #expect(engine.scrollAction == .alternateKeys)
        grid.scrollViewDidScroll(scroll)
        grid.scrollViewDidEndDecelerating(scroll)
        #expect(
            !channel.inputNotice.contains("Not sent"),
            "history fling must not become arrows: \(channel.inputNotice)"
        )

        engine.receive(Data("\u{1b}[?1049l".utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        #expect(engine.scrollAction == .history)
        #expect(engine.scrollbar.offset == liveOffset, "leaving less restores the same history row")
        engine.receive(Data("\u{1b}[?1000h\u{1b}[?1006h".utf8))
        #expect(engine.scrollAction == .mouseWheel)
        grid.scrollViewDidScroll(scroll)
        grid.scrollViewDidEndDecelerating(scroll)
        #expect(
            !channel.inputNotice.contains("Not sent"),
            "history fling must not become wheel reports: \(channel.inputNotice)"
        )
        #expect(engine.scrollbar.offset == liveOffset, "mouse mode must not rewrite history")
    }

    @Test func quittingAltOrMouseMidFlingDoesNotJumpHistory() throws {
        let channel = try SSHTerminalChannel()
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { _ in })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        let engine = channel.engine
        engine.receive(Data((1...300).map { "line \($0)\r\n" }.joined().utf8))
        engine.scrollToRow(0)
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        #expect(engine.scrollbar.offset == 0)

        engine.receive(Data("\u{1b}[?1049h".utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        #expect(engine.scrollAction == .alternateKeys)
        #expect(scroll.contentSize.height > scroll.bounds.height * 8)
        engine.receive(Data("\u{1b}[?1049l".utf8))
        #expect(engine.scrollAction == .history)
        grid.scrollViewDidScroll(scroll)
        grid.scrollViewDidEndDecelerating(scroll)
        #expect(engine.scrollbar.offset == 0, "quitting less must not jump history")
        #expect(
            !channel.inputNotice.contains("Not sent"),
            "pending arrows must not reach the shell: \(channel.inputNotice)"
        )

        engine.receive(Data("\u{1b}[?1000h\u{1b}[?1006h".utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        #expect(engine.scrollAction == .mouseWheel)
        engine.receive(Data("\u{1b}[?1000l".utf8))
        #expect(engine.scrollAction == .history)
        grid.scrollViewDidScroll(scroll)
        grid.scrollViewDidEndDecelerating(scroll)
        #expect(engine.scrollbar.offset == 0, "leaving mouse reporting must not jump history")
        #expect(!channel.inputNotice.contains("Not sent"))
    }

    @Test func touchDownDropsQueuedFlingStepsBeforeFlush() throws {
        let channel = try SSHTerminalChannel()
        let grid = SSHTerminalGridView(channel: channel, paste: { _ in }, followChanged: { _ in })
        let mounted = try MountedTouchGrid(grid)
        defer { mounted.dismiss(); channel.close(reason: "done") }
        channel.engine.receive(Data("\u{1b}[?1049h".utf8))
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let scroll = try #require(grid.subviews.compactMap { $0 as? UIScrollView }.first)
        let mid = scroll.contentOffset.y
        scroll.setContentOffset(CGPoint(x: 0, y: max(0, mid - 200)), animated: false)
        grid.scrollViewDidScroll(scroll)
        grid.scrollViewWillBeginDragging(scroll)
        grid.scrollViewDidEndDragging(scroll, willDecelerate: false)
        #expect(
            !channel.inputNotice.contains("Not sent"),
            "touch-down must drop queued arrows: \(channel.inputNotice)"
        )
    }
}

@MainActor
private final class MountedTouchGrid {
    let window: UIWindow
    let grid: SSHTerminalGridView

    init(_ grid: SSHTerminalGridView, height: CGFloat = 844) throws {
        self.grid = grid
        let host = UIViewController()
        grid.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: host.view.topAnchor),
            grid.bottomAnchor.constraint(equalTo: host.view.bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
        ])
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: height)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
    }

    /// The middle of the cell the grid draws at `column`, `row`: columns sit
    /// past `SSHTerminalGridInset`'s side padding.
    func point(column: Int, row: Int) throws -> CGPoint {
        let cell = grid.cellSize
        #expect(cell.width > 0 && cell.height > 0)
        let originX = SSHTerminalGridInset.originX(
            width: grid.bounds.width, columns: grid.channel.engine.geometry.columns,
            cellWidth: cell.width, scale: grid.traitCollection.displayScale
        )
        return CGPoint(
            x: originX + cell.width * CGFloat(column) + cell.width / 2,
            y: cell.height * CGFloat(row) + cell.height / 2
        )
    }

    /// Waits for the engine to take the size the grid laid out: the channel
    /// applies it after its resize coalescing, and until then the engine's
    /// default 80 columns overflow the view and leave no side padding.
    func sized() async throws {
        let laidOut = try #require(grid.geometry(for: grid.bounds.size))
        for _ in 0..<100 where grid.channel.engine.geometry != laidOut {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(grid.channel.engine.geometry == laidOut)
    }

    /// A hold at `start` dragged to `end` and lifted, through the grid's own
    /// long-press handler.
    func holdDrag(from start: CGPoint, to end: CGPoint) {
        let press = ScriptedPress()
        for (state, point) in [(UIGestureRecognizer.State.began, start), (.changed, end), (.ended, end)] {
            press.scriptedState = state
            press.scriptedLocation = point
            _ = grid.perform(NSSelectorFromString("longPressed:"), with: press)
        }
    }

    private final class ScriptedPress: UILongPressGestureRecognizer {
        var scriptedState = UIGestureRecognizer.State.possible
        var scriptedLocation = CGPoint.zero
        override var state: UIGestureRecognizer.State {
            get { scriptedState }
            set { scriptedState = newValue }
        }

        override func location(in view: UIView?) -> CGPoint { scriptedLocation }
    }

    func dismiss() {
        window.isHidden = true
        window.rootViewController = nil
    }
}
