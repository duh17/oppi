import Testing
import UIKit
@testable import Oppi

/// The slide between a Rex terminal's panes, on a real grid in a window: what
/// covers the grid, and when it lets go.
@Suite("SSH terminal pane transition", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct SSHTerminalPaneTransitionTests {
    @MainActor
    final class Rig {
        let window: UIWindow
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        let grid: SSHTerminalGridView
        var transition: SSHTerminalPaneTransition { grid.paneTransition }

        init() throws {
            grid = SSHTerminalGridView(channel: try SSHTerminalChannel(), paste: { _ in }, followChanged: { _ in })
            grid.frame = container.bounds
            container.addSubview(grid)
            let host = UIViewController()
            host.view.addSubview(container)
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = host
            window.makeKeyAndVisible()
            container.layoutIfNeeded()
        }

        func dismiss() {
            window.isHidden = true
            window.rootViewController = nil
        }

        /// What sits above the grid in its container: the placeholder, then the old screen.
        var layers: [UIView] { container.subviews.filter { $0 !== grid } }

        /// A drag far enough to commit, lifted: the old screen slides off.
        func commit(step: Int = 1) {
            #expect(transition.beginDrag())
            transition.drag(translationX: CGFloat(-step) * 150, neighbour: "next", offersNewPane: false)
            transition.endDrag(committing: step, velocityX: CGFloat(-step) * 800)
        }
    }

    func settle(_ rig: Rig, to phase: SSHTerminalPaneTransition.Phase) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(5)) { rig.transition.phase == phase }
    }



    /// A release on the card slides it in and keeps it up while the host opens
    /// the pane, however long that takes (the pane's snapshot has not been
    /// asked for yet, so the grid's old screen must not show). Once the pane
    /// is open the card takes its name and lifts like any switch's.
    @Test func theNewPaneCardStaysUntilThePaneIsOpenThenWaitsForItsSnapshot() async throws {
        let rig = try Rig()
        defer { rig.dismiss() }
        rig.transition.revealTimeout = .milliseconds(100)
        #expect(rig.transition.beginDrag())
        rig.transition.drag(translationX: -150, neighbour: nil, offersNewPane: true)
        rig.transition.endDragCreatingPane(velocityX: -800)
        #expect(rig.transition.phase == .settling && rig.transition.isAwaitingCreation)
        #expect(await settle(rig, to: .covering))
        #expect(rig.layers.count == 1 && rig.transition.placeholderTitle == "New Pane\u{2026}")

        // The old pane's screen is on the grid: neither a frame nor a snapshot of it lifts the card.
        rig.transition.snapshotRestored(of: "a", expecting: "a")
        rig.transition.frameDrawn()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { rig.transition.phase == .covering })

        rig.transition.paneCreated(named: "shell")
        #expect(!rig.transition.isAwaitingCreation && rig.transition.placeholderTitle == "shell" && !rig.transition.isShowingNewPaneCard)
        rig.transition.frameDrawn()
        #expect(rig.transition.phase == .covering, "the new pane's snapshot is still to come")
        rig.transition.snapshotRestored(of: "new", expecting: "new")
        rig.transition.frameDrawn()
        #expect(rig.transition.phase == .idle)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { rig.layers.isEmpty })
    }


    /// A host that never answers cannot leave the card up for ever: after the
    /// creation timeout it goes, and a pane that opens later is a switch of its own.
    @Test func aNewPaneThatNeverOpensIsRevealedAfterTheCreationTimeout() async throws {
        let rig = try Rig()
        defer { rig.dismiss() }
        rig.transition.creationTimeout = .milliseconds(1200)
        rig.transition.slideToNewPane()
        #expect(rig.transition.phase == .settling && rig.transition.isAwaitingCreation)
        #expect(await settle(rig, to: .covering))
        #expect(await settle(rig, to: .idle), "the timeout reveals whatever the grid shows")
        #expect(!rig.transition.isAwaitingCreation)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { rig.layers.isEmpty })

        rig.transition.paneCreated(named: "late")
        #expect(rig.transition.phase == .settling && rig.transition.placeholderTitle == "late", "the late pane slides in like a switch")
    }





    /// A pane that never answers cannot leave the grid blank.
    @Test func aPaneThatNeverAnswersIsRevealedAfterTheTimeout() async throws {
        let rig = try Rig()
        defer { rig.dismiss() }
        // Longer than the slide, so the cover is seen before the timeout lifts it.
        rig.transition.revealTimeout = .milliseconds(1200)
        rig.commit()
        #expect(await settle(rig, to: .covering))
        #expect(rig.transition.isPlaceholderShown)
        #expect(await settle(rig, to: .idle), "the timeout reveals whatever the grid shows")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { rig.layers.isEmpty })
    }

    /// A snapshot nobody waits for (the first open, a reconnect) lifts and
    /// covers nothing.
    @Test func aSnapshotWithNoSwitchBehindItChangesNothing() throws {
        let rig = try Rig()
        defer { rig.dismiss() }
        rig.transition.snapshotRestored(of: "b", expecting: "b")
        rig.transition.frameDrawn()
        #expect(rig.transition.phase == .idle && rig.layers.isEmpty)
    }

    /// A second switch while the cover is up waits for the newest pane's
    /// snapshot, not the one before it: B's snapshot can still land after C was
    /// asked for, and it is not the screen the cover stands in for.
    @Test func aSecondSwitchWhileCoveredWaitsForTheNewestPanesSnapshot() async throws {
        let rig = try Rig()
        defer { rig.dismiss() }
        rig.transition.slide(toward: 1, neighbour: "b")
        #expect(await settle(rig, to: .covering))
        rig.transition.slide(toward: 1, neighbour: "c")
        #expect(rig.transition.placeholderTitle == "c")

        // B's snapshot lands after C was asked for.
        rig.transition.snapshotRestored(of: "b", expecting: "c")
        rig.transition.frameDrawn()
        #expect(rig.transition.phase == .covering, "b's screen is not c's")
        rig.transition.snapshotRestored(of: "c", expecting: "c")
        rig.transition.frameDrawn()
        #expect(rig.transition.phase == .idle)
    }

    /// The same overtaking while the first slide is still running.
    @Test func anOvertakenSwitchsSnapshotDoesNotLiftTheCoverWhileSliding() async throws {
        let rig = try Rig()
        defer { rig.dismiss() }
        rig.transition.slide(toward: 1, neighbour: "b")
        #expect(rig.transition.phase == .settling)
        rig.transition.slide(toward: 1, neighbour: "c")
        rig.transition.snapshotRestored(of: "b", expecting: "c")
        rig.transition.frameDrawn()
        #expect(await settle(rig, to: .covering), "the slide ends, and the cover stays")
        rig.transition.frameDrawn()
        #expect(rig.transition.phase == .covering)
        rig.transition.snapshotRestored(of: "c", expecting: "c")
        rig.transition.frameDrawn()
        #expect(rig.transition.phase == .idle)
    }



    /// A grid taken out of its screen (a terminal switch) must not leave the
    /// slide's views behind in the parent it left.
    @Test func aGridThatLeavesItsViewTakesTheSlideWithIt() throws {
        let rig = try Rig()
        defer { rig.dismiss() }
        rig.commit()
        #expect(rig.layers.count == 2)
        rig.grid.removeFromSuperview()
        #expect(rig.container.subviews.isEmpty && rig.transition.phase == .idle)
    }


    /// A grid that leaves its view mid-swipe ends the switch; a switch that
    /// cannot slide (no view to slide in) still began and settled.
    @Test func aDroppedOrUnslidableSwitchStillSettles() throws {
        let rig = try Rig()
        defer { rig.dismiss() }
        var events: [Bool] = []
        rig.transition.onSwitching = { events.append($0) }
        #expect(rig.transition.beginDrag())
        rig.grid.removeFromSuperview()
        #expect(events == [true, false])

        events = []
        rig.transition.slide(toward: 1, neighbour: "next")
        #expect(events == [true, false])
    }
}
