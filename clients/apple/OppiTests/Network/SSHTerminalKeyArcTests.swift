import Foundation
import GhosttyVt
import Testing
import UIKit
@testable import Oppi

@Suite("Terminal key swipes, holds, and locks", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct SSHTerminalKeyArcTests {
    private func caps(_ key: String, _ program: String?, userFile: String? = nil) throws -> [String] {
        let actions = try program.map { try SSHTerminalKeymap.actions(for: #require(SSHTerminalKeymap.profile(for: $0)), userFile: userFile) } ?? []
        return SSHTerminalKeyArc.items(for: key, actions: actions).map { "\($0.cap) \($0.title ?? "")" }
    }

    @Test func eachKeyOffersInterruptFirstThenTheProgramsOwnBindings() throws {
        #expect(try caps("control", "claude") == ["^C Interrupt", "^D Exit", "^O Transcript", "^T Todos", "^B Background"])
        #expect(try caps("alt", "claude") == ["\u{2325}P Model"])
        #expect(try caps("tab", "claude") == ["\u{21E7}Tab Mode"])
        #expect(try caps("escape", "claude") == ["Esc Esc Twice"])
        #expect(try caps("control", "shell") == ["^C Interrupt", "^D Exit", "^R History", "^L Clear"])
        #expect(try caps("alt", "shell").isEmpty) // no Alt bindings: the key has no gesture
        #expect(try caps("tab", "pi") == ["\u{21E7}Tab Thinking"])
        // A program that binds ^C names it, and it is offered once.
        #expect(try caps("control", "pi", userFile: #"{"app.interrupt":"ctrl+c"}"#).prefix(2) == ["^C Stop", "^D Exit"])
        #expect(try caps("control", "pi", userFile: #"{"app.interrupt":"ctrl+c"}"#).filter { $0.hasPrefix("^C") }.count == 1)
        #expect(SSHTerminalKeyArc.items(for: "left", actions: []).isEmpty)
    }

    @Test func aHoldSendsOnlyAfterSlidingOffTheKeyAndDraggingDownDrops() {
        let columns: [ClosedRange<CGFloat>] = [4...64, 64...124, 124...184]
        let key: ClosedRange<CGFloat> = 60...130
        // On the key: a swipe means the first item, a hold means nothing yet.
        #expect(SSHTerminalKeyArc.selection(x: 150, y: 80, columns: columns, key: key, onKey: 0) == 0)
        #expect(SSHTerminalKeyArc.selection(x: 150, y: 80, columns: columns, key: key, onKey: nil) == nil)
        // Above it: the nearest column, clamped at the ends.
        #expect(SSHTerminalKeyArc.selection(x: 100, y: 20, columns: columns, key: key, onKey: nil) == 1)
        #expect(SSHTerminalKeyArc.selection(x: 400, y: 20, columns: columns, key: key, onKey: nil) == 2)
        #expect(SSHTerminalKeyArc.selection(x: -30, y: 20, columns: columns, key: key, onKey: 0) == 0)
        // A swipe that drifts up to one item sideways still means the first.
        #expect(SSHTerminalKeyArc.selection(x: 110, y: 20, columns: columns, key: key, onKey: 0, sticky: 56) == 0)
        #expect(SSHTerminalKeyArc.selection(x: 150, y: 20, columns: columns, key: key, onKey: 0, sticky: 56) == 2)
        // Below it: dropped.
        #expect(SSHTerminalKeyArc.selection(x: 30, y: 140, columns: columns, key: key, onKey: 0) == nil)
    }

    @Test func aLockedModifierStaysOnUntilTappedOff() throws {
        let ctrl = GhosttyMods(GHOSTTY_MODS_CTRL)
        var latch = SSHTerminalModifierLatch()
        latch.lock(ctrl)
        #expect(latch.take() == ctrl)
        #expect(latch.take() == ctrl) // every key, not just the next
        #expect(latch.isLocked(ctrl))
        latch.toggle(ctrl)
        #expect(!latch.isArmed(ctrl) && !latch.isLocked(ctrl))
        #expect(latch.take() == 0)
    }

    @Test func doubleTappingCtrlLocksItAndASlowSecondTapTurnsItOff() {
        let ctrl = GhosttyMods(GHOSTTY_MODS_CTRL)
        var latch = SSHTerminalModifierLatch()
        let strip = SSHTerminalKeyStripView(handlers: .init(
            toggleModifier: { latch.toggle($0) },
            lockModifier: { latch.lock($0) },
            latch: { latch }
        ))
        strip.tapModifier(ctrl, at: 10)
        strip.tapModifier(ctrl, at: 10.2)
        #expect(latch.isLocked(ctrl))
        strip.tapModifier(ctrl, at: 10.3) // a third tap turns the lock off
        #expect(!latch.isArmed(ctrl))
        strip.tapModifier(ctrl, at: 20)
        strip.tapModifier(ctrl, at: 21)
        #expect(!latch.isArmed(ctrl) && !latch.isLocked(ctrl))
    }

    @Test func gestureKeysCarryTheirItemsForVoiceOver() throws {
        func find(_ root: UIView, _ id: String) -> UIView? {
            if root.accessibilityIdentifier == id { return root }
            return root.subviews.lazy.compactMap { find($0, id) }.first
        }
        let claude = try #require(SSHTerminalKeymap.profile(for: "claude"))
        let strip = SSHTerminalKeyStripView(handlers: .init())
        strip.apply(actions: SSHTerminalKeymap.actions(for: claude, userFile: nil), colors: .placeholder, foreground: .label, background: .black)
        let control = try #require(find(strip, "sshTerminal.control"))
        #expect(control.accessibilityCustomActions?.map(\.name).prefix(2) == ["Send ^C, Interrupt", "Send ^D, Exit"])
        #expect(control.accessibilityCustomActions?.last?.name == "Lock Ctrl")
        // Alt's keys are the program's: a hold shows them, a swipe does not send one.
        let alt = try #require(find(strip, "sshTerminal.alt"))
        #expect(alt.accessibilityCustomActions?.map(\.name) == ["Send \u{2325}P, Model", "Lock Alt"])
        #expect(alt.accessibilityHint == "Touch and hold for more keys.")
        #expect(!(alt.gestureRecognizers ?? []).contains { $0 is UIPanGestureRecognizer })
        #expect(control.accessibilityHint == "Swipe up for ^C. Touch and hold for more keys.")
        #expect(find(strip, "sshTerminal.escape")?.accessibilityCustomActions?.map(\.name) == ["Send Esc Esc, Twice"])
        #expect(find(strip, "sshTerminal.left")?.accessibilityCustomActions?.isEmpty ?? true)
    }
}
