import UIKit

/// Back swipe with the bar hidden. The navigation controller's own delegates
/// filter touches through a private event check that refuses every touch
/// while the bar is hidden. Where a screen always hides it (the terminal, a
/// chat's tab), this delegate answers with the navigation controller's public
/// decisions only: same edge, same Back button exclusion, same begin rule.
@MainActor
final class HiddenBarBackSwipe: NSObject, UIGestureRecognizerDelegate {
    private struct Taken {
        weak var gesture: UIGestureRecognizer?
        weak var original: (any UIGestureRecognizerDelegate)?
    }

    /// Whether something is asked in the swipe's place.
    var asksFirst: (() -> Bool)?
    private weak var navigation: UINavigationController?
    private var taken: [Taken] = []

    /// `fromContent`: the swipe that begins anywhere on the page as well, as with a bar. Not where a drag to the right
    /// is the screen's own (the terminal).
    init?(navigation: UINavigationController?, fromContent: Bool = false) {
        guard let navigation, let edge = navigation.interactivePopGestureRecognizer else { return nil }
        self.navigation = navigation
        super.init()
        for gesture in [edge, fromContent ? navigation.interactiveContentPopGestureRecognizer : nil].compactMap(\.self) {
            taken.append(Taken(gesture: gesture, original: gesture.delegate))
            gesture.delegate = self
        }
    }

    func uninstall() {
        for item in taken where item.gesture?.delegate === self { item.gesture?.delegate = item.original }
    }

    private func original(of gesture: UIGestureRecognizer) -> (any UIGestureRecognizerDelegate)? {
        taken.first { $0.gesture === gesture }?.original
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        original(of: gesture)?.gestureRecognizer?(gesture, shouldReceive: touch) ?? true
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let navigation, navigation.viewControllers.count > 1 else { return false }
        return original(of: gesture)?.gestureRecognizerShouldBegin?(gesture) != false && asksFirst?() != true
    }

    func gestureRecognizer(
        _ gesture: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        original(of: gesture)?.gestureRecognizer?(gesture, shouldRecognizeSimultaneouslyWith: other) ?? false
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        original(of: gesture)?.gestureRecognizer?(gesture, shouldRequireFailureOf: other) ?? false
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        original(of: gesture)?.gestureRecognizer?(gesture, shouldBeRequiredToFailBy: other) ?? false
    }
}
