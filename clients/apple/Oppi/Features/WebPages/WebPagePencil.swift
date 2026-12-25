import UIKit

/// What only the app hears of an Apple Pencil, told to the page in front (`oppi.pencil`): a double tap, a squeeze,
/// and beside them a tap with two fingers. Which of its commands each runs is the page's own; the app names none.
@MainActor
final class WebPagePencil: NSObject, UIPencilInteractionDelegate, UIGestureRecognizerDelegate {
    enum Gesture: String {
        case doubleTap, squeeze, twoFingerTap

        var message: [String: Any] { ["kind": "oppi.pencil", "gesture": rawValue] }
    }

    private weak var page: UIViewController?
    private let isShowing: () -> Bool
    private let send: ([String: Any]) -> Void

    init(on page: UIViewController, isShowing: @escaping () -> Bool, send: @escaping ([String: Any]) -> Void) {
        self.page = page
        self.isShowing = isShowing
        self.send = send
        super.init()
        page.view.addInteraction(UIPencilInteraction(delegate: self))
        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedWithTwoFingers))
        tap.numberOfTouchesRequired = 2
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tap.cancelsTouchesInView = false
        tap.delegate = self
        page.view.addGestureRecognizer(tap)
    }

    /// Whether only the pen draws here, as the person set it for this iPad; nil where there is none, so a finger draws.
    static func isPencilOnly(on traits: UITraitCollection, asSet: Bool = UIPencilInteraction.prefersPencilOnlyDrawing) -> Bool? {
        traits.userInterfaceIdiom == .pad ? asSet : nil
    }

    /// Tells the page, while it is the one in front: iOS gives the pen's gestures to everything in the window.
    func tell(_ gesture: Gesture) {
        guard isShowing(), isInFront else { return }
        send(gesture.message)
    }

    private var isInFront: Bool {
        guard let page, let window = page.viewIfLoaded?.window, var front = window.rootViewController else { return false }
        while let presented = front.presentedViewController, !presented.isBeingDismissed { front = presented }
        var holder: UIViewController? = page
        while let one = holder, one !== front { holder = one.parent }
        guard holder != nil else { return false }
        // A pane behind another keeps its place in the window.
        return sequence(first: page.view as UIView, next: \.superview).allSatisfy { !$0.isHidden }
    }

    @objc private func tappedWithTwoFingers() { tell(.twoFingerTap) }

    // "Off" in Settings holds here too. What else is chosen there is meant for apps with tools of their own.

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        if UIPencilInteraction.preferredTapAction != .ignore { tell(.doubleTap) }
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        if squeeze.phase == .ended, UIPencilInteraction.preferredSqueezeAction != .ignore { tell(.squeeze) }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
