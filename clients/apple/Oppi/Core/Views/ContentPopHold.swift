import UIKit

/// Holds off a stack's full-width back gesture (`interactiveContentPopGestureRecognizer`) while a web page
/// is on screen, so a left-to-right stroke on a canvas is the page's own and does not leave it. The back
/// swipe from the screen's very edge and the Back button keep working. While the page has a place of its own
/// to go back to, that swipe is the page's too (`edge`).
@MainActor
struct ContentPopHold {
    private weak var held: UINavigationController?
    private var holdsEdge = false

    /// Holds `navigation`'s gesture, and gives back the one held before; nil holds none.
    mutating func hold(_ navigation: UINavigationController?, edge: Bool = false) {
        if navigation !== held || edge != holdsEdge, holdsEdge {
            held?.interactivePopGestureRecognizer?.isEnabled = true
            holdsEdge = false
        }
        if navigation !== held {
            held?.interactiveContentPopGestureRecognizer?.isEnabled = true
            navigation?.interactiveContentPopGestureRecognizer?.isEnabled = false
            held = navigation
        }
        guard edge, !holdsEdge, let navigation else { return }
        navigation.interactivePopGestureRecognizer?.isEnabled = false
        holdsEdge = true
    }
}
