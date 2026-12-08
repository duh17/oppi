import CoreGraphics
import UIKit

/// The terminal has no navigation bar. Back sits in a glass pill at the bottom
/// leading corner; the program status, the bar's buttons, and the … menu share
/// one centred pill between Back and the trailing end, where a Rex session's
/// pane switcher has a pill of its own. The bar ends at the keyboard layout
/// guide, and the grid ends above it, so it never covers a terminal row.
enum SSHTerminalFloatingControls {
    /// Rows the grid leaves free for the bottom bar. Only with the keyboard
    /// down: with a docked keyboard up the bar is gone, and when a broken
    /// connection brings it back it floats over the grid's bottom rows instead
    /// of taking them. A connection change therefore never resizes the shell;
    /// only a keyboard change does, and it already sends one.
    @MainActor
    static func bottomBarReserve(keyboardUp: Bool) -> CGFloat {
        keyboardUp ? 0 : SSHTerminalBottomBar.reserve
    }

    /// Dot on the Back pill: a pane waiting in Herdr or Rex, or a blocked
    /// program. Same signals as the multiplexer buttons' attention tint and the
    /// waiting-program card. OSC 9 notifications are not this.
    static func attentionPending(multiplexersWaiting: Int, blockedProgram: Bool) -> Bool {
        multiplexersWaiting > 0 || blockedProgram
    }
}

/// Bottom bar geometry. The glass is 36 pt tall, inset 4 pt from the top of a
/// 44 pt container, which rests 4 pt above the keyboard layout guide (the
/// bottom safe area without a keyboard). The container's top inset is where
/// the pills' 4 pt touch outset lives, so a finger just above the glass still
/// reaches the button; the grid keeps 8 pt more free so no row touches the
/// glass. Hiding the bar gives all of it back to the grid, inside the one
/// resize a keyboard change sends.
@MainActor
enum SSHTerminalBottomBar {
    static let pillHeight = SSHTerminalGlassPill.height
    static let topInset: CGFloat = 4
    static let bottomInset: CGFloat = 4
    static let gridGap: CGFloat = 8
    /// The container's height while the bar shows: a 44 pt touch target.
    static let shownHeight = pillHeight + topInset + bottomInset
    /// Rows the grid leaves free while the bar shows.
    static let reserve = shownHeight + gridGap
    /// Back and the pane switcher's pill sit this far inside the safe area.
    static let sideInset: CGFloat = 12
    /// The least room between Back and the centred pill, and between it and the pane switcher.
    static let pillGap: CGFloat = 8

    /// The bar's bottom: the keyboard layout guide, which rests on the bottom
    /// safe area and rides the keyboard, or, held, the bottom safe area, where
    /// a comment bubble's keyboard cannot move it.
    static func bottom(of bar: UIView, in view: UIView, held: Bool) -> NSLayoutConstraint {
        bar.bottomAnchor.constraint(
            equalTo: held ? view.safeAreaLayoutGuide.bottomAnchor : view.keyboardLayoutGuide.topAnchor
        )
    }

    /// The width between Back and what sits at the trailing end: the Rex pane
    /// switcher's pill while it shows, else the screen's edge. The pill
    /// lives in it; it is centred on the screen when it fits there
    /// (`pillMinX`).
    static func roomWidth(width: CGFloat, safeInsets: UIEdgeInsets, rexPanesShown: Bool) -> CGFloat {
        let reserve = rexPanesShown ? SSHTerminalGlassPill.itemWidth + pillGap : 0
        return width - safeInsets.left - safeInsets.right - 2 * sideInset
            - SSHTerminalGlassPill.height - pillGap - reserve
    }

    /// Where the pill's leading edge is, for a pill `pillWidth` wide in a bar
    /// `viewWidth` wide: centered on the screen, unless that would bring an
    /// edge closer than `pillGap` to Back or to the pane switcher's pill (or
    /// the side inset at the trailing edge), when it moves just far enough. A
    /// pill wider than its room (the capacity prevents it) starts at the room's
    /// leading edge.
    static func pillMinX(pillWidth: CGFloat, viewWidth: CGFloat, safeInsets: UIEdgeInsets, rexPanesShown: Bool) -> CGFloat {
        let lower = safeInsets.left + sideInset + SSHTerminalGlassPill.height + pillGap
        let reserve = rexPanesShown ? SSHTerminalGlassPill.itemWidth + pillGap : 0
        let upper = viewWidth - safeInsets.right - sideInset - reserve
        let centered = (viewWidth - pillWidth) / 2
        return max(lower, min(centered, upper - pillWidth))
    }

    /// How many buttons the pill has room for besides its fixed items (the
    /// program-status symbol while shown, and …): whole 44 pt items in
    /// `roomWidth` (`BarCapacity`). Whatever is left over goes to the … menu.
    static func capacity(width: CGFloat, safeInsets: UIEdgeInsets, rexPanesShown: Bool, fixedItems: Int) -> Int {
        let item = SSHTerminalGlassPill.itemWidth
        let room = roomWidth(width: width, safeInsets: safeInsets, rexPanesShown: rexPanesShown)
        return BarCapacity.slots(width: room, fixed: CGFloat(fixedItems) * item, slotWidth: item)
    }
}

/// The bar's second surface: while a docked keyboard is up, the terminal
/// keyboard's accessory carries the bar's buttons as a right-aligned group in
/// its second row, … in its trailing dock above ⌄, and Back in a leading
/// dock on regular width. The accessory keeps its 92 pt, so moving the bar
/// there never resizes the remote shell.
enum SSHTerminalKeyboardBar {
    /// Width of each dock: a 44 pt key with its margins and gap.
    static let dockWidth: CGFloat = 52
    /// What the program row always keeps for Paste and about two of the
    /// program's keys; the group takes only what it draws, so the program
    /// keys keep the rest and scroll as before.
    static let programRowReserve: CGFloat = 250

    /// Exactly one surface carries the bar: the accessory while it is on
    /// screen (the grid holds the keyboard) and the connection is good, else
    /// the floating pill. The accessory is on screen whenever the grid is
    /// first responder: above a docked keyboard, and also at the bottom edge
    /// under a floating iPad keyboard, where it covers the pill, so the rule
    /// is the accessory's presence, not a docked keyboard. A broken connection
    /// brings back the pill with Back and Reconnect, and the accessory drops
    /// to its keys.
    static func carriesBar(accessoryShown: Bool, connected: Bool) -> Bool {
        accessoryShown && connected
    }

    /// How many bar buttons the accessory's second row takes: whole 44 pt
    /// slots of what the docks and the program row's reserve leave.
    static func capacity(width: CGFloat, safeInsets: UIEdgeInsets, showsBack: Bool) -> Int {
        BarCapacity.slots(
            width: width - safeInsets.left - safeInsets.right,
            fixed: dockWidth + (showsBack ? dockWidth : 0) + programRowReserve
        )
    }
}

/// What the pill's capacity depends on besides the layout and what sits
/// beside it: the bar's width and its side safe-area insets.
struct SSHTerminalBarFit: Equatable {
    var width: CGFloat = 0
    var left: CGFloat = 0
    var right: CGFloat = 0

    init() {}

    @MainActor
    init(_ view: UIView) {
        width = view.bounds.width
        left = view.safeAreaInsets.left
        right = view.safeAreaInsets.right
    }
}

/// Docked software keyboard covering the bottom of this terminal's display.
/// A floating iPad keyboard is not "up". A keyboard on the Duo's other
/// display is ignored: the notification's object is the keyboard's screen,
/// and its frame is in that screen's coordinate space.
enum SSHTerminalKeyboard {
    struct Animation {
        var duration: TimeInterval
        var options: UIView.AnimationOptions
    }

    static func isUp(endFrameInView: CGRect, viewBounds: CGRect) -> Bool {
        let overlap = endFrameInView.intersection(viewBounds)
        guard overlap.height > 1, overlap.width > 1 else { return false }
        // Docked to this view's bottom (phone, Duo inner, iPad docked),
        // even when the keyboard is only as wide as one Duo panel.
        return overlap.maxY >= viewBounds.maxY - 2
    }

    /// The keyboard's end frame in `view`, or nil when the keyboard is on
    /// another display than the view's (or the notification names none).
    @MainActor
    static func endFrame(
        _ frame: CGRect,
        keyboardScreen: AnyObject?,
        viewScreen: AnyObject?,
        screenSpace: any UICoordinateSpace,
        in view: any UICoordinateSpace
    ) -> CGRect? {
        guard let keyboardScreen, let viewScreen, keyboardScreen === viewScreen else { return nil }
        return screenSpace.convert(frame, to: view)
    }

    /// Where the keyboard layout guide's top settles, in view coordinates.
    /// The guide follows a docked keyboard and otherwise rests on the bottom
    /// safe area; it does not follow a floating keyboard.
    static func settledGuideTop(endFrameInView: CGRect, viewBounds: CGRect, bottomSafeArea: CGFloat) -> CGFloat {
        let safeBottom = viewBounds.maxY - bottomSafeArea
        guard isUp(endFrameInView: endFrameInView, viewBounds: viewBounds) else { return safeBottom }
        return min(endFrameInView.minY, safeBottom)
    }

    /// The grid's size once the keyboard settles. Its top is fixed; its
    /// bottom moves with the keyboard guide.
    static func settledGridSize(current: CGSize, guideTop: CGFloat, settledGuideTop: CGFloat) -> CGSize {
        CGSize(width: current.width, height: max(0, current.height + settledGuideTop - guideTop))
    }

    static func animation(duration: TimeInterval, curve: UInt) -> Animation {
        Animation(
            duration: duration,
            options: UIView.AnimationOptions(rawValue: curve << 16).union(.beginFromCurrentState)
        )
    }
}
