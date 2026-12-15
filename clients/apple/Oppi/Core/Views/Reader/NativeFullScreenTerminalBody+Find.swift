import UIKit

/// Find in terminal output: the system find bar over the displayed text, the
/// same text Copy copies. A match is searched within one virtualized chunk, so
/// one that spans two chunks' boundary is not found.
extension NativeFullScreenTerminalBody: UIFindInteractionDelegate {
    func findInteraction(_ interaction: UIFindInteraction, sessionFor view: UIView) -> UIFindSession? {
        SegmentedFindSession(body: self)
    }

    func findInteraction(_ interaction: UIFindInteraction, didEnd session: UIFindSession) {
        markFindMatches([])
    }

    /// The find bar rides on the first responder (`presentFind`).
    override var canBecomeFirstResponder: Bool { true }
}
