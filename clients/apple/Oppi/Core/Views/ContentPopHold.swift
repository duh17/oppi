import UIKit

/// Holds off a stack's full-width back gesture (`interactiveContentPopGestureRecognizer`) while a web page
/// is on screen, so a left-to-right stroke on a canvas is the page's own and does not leave it. The back
/// swipe from the screen's very edge and the Back button keep working.
@MainActor
struct ContentPopHold {
    private weak var held: UINavigationController?

    /// Holds `navigation`'s gesture, and gives back the one held before; nil holds none.
    mutating func hold(_ navigation: UINavigationController?) {
        guard navigation !== held else { return }
        held?.interactiveContentPopGestureRecognizer?.isEnabled = true
        navigation?.interactiveContentPopGestureRecognizer?.isEnabled = false
        held = navigation
    }
}
