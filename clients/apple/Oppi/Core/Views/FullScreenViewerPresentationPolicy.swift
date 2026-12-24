import UIKit

/// A modal that stays while a file its words link to opens above it: a question someone is in
/// the middle of answering. Any other link closes it first, like a reader, and never opens under it.
@MainActor
protocol LinksOpenAbove: UIViewController {}

@MainActor
enum FullScreenViewerPresentationPolicy {
    /// The modal in front of `root` that a linked file opens above, if one asks for that.
    static func screenForLinksAbove(from root: UIViewController?) -> UIViewController? {
        var front = root?.presentedViewController
        var stays = false
        while let screen = front {
            stays = stays || screen is LinksOpenAbove
            guard let above = screen.presentedViewController, !above.isBeingDismissed else { break }
            front = above
        }
        return stays ? front : nil
    }

    /// A wide window is covered; a compact one gets the large page sheet. The
    /// window decides, not `presenter`'s pane, which may lay out compact
    /// beside another.
    static func configureLargePresentation(
        _ controller: UIViewController,
        over presenter: UIViewController
    ) {
        if AdaptiveWidth.windowIsWide(presenter.view) {
            controller.modalPresentationStyle = .overFullScreen
            controller.modalTransitionStyle = .coverVertical
            return
        }

        controller.modalPresentationStyle = .pageSheet
        if let sheet = controller.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
    }

    /// Presented document overlay that would hide workspace stack pushes.
    /// Walks the presented chain only. The overlay is a
    /// ``FullScreenCodeViewController`` or a router-presented host that
    /// contains one in its children or navigation stack. Embedded pushed
    /// viewers are not selected.
    static func coveringPresentedDocumentOverlay(
        from root: UIViewController
    ) -> UIViewController? {
        var current: UIViewController? = root.presentedViewController
        while let presented = current {
            if containsFullScreenCodeViewer(presented) {
                return presented
            }
            current = presented.presentedViewController
        }
        return nil
    }

    /// Dismiss the covering document overlay in `root`'s window, and every
    /// modal under it, then run `navigate` if `shouldNavigate` is still true.
    /// Session and file resource opens share this seam so a wiki/file/session
    /// tap cannot push under a modal reader, nor under the sheet the reader
    /// was opened from (an Ask sheet's option detail, say): the push lands on
    /// the window's stack, beneath every modal.
    static func dismissCoveringOverlayThenNavigate(
        from root: UIViewController?,
        animated: Bool = true,
        shouldNavigate: () -> Bool = { true },
        navigate: () -> Void
    ) async {
        await dismissCoveringPresentedDocumentOverlay(from: root, animated: animated)
        guard shouldNavigate() else { return }
        navigate()
    }

    private static func containsFullScreenCodeViewer(_ controller: UIViewController) -> Bool {
        if controller is FullScreenCodeViewController || controller is LinksOpenAbove {
            return true
        }
        if let navigation = controller as? UINavigationController {
            if navigation.viewControllers.contains(where: containsFullScreenCodeViewer) {
                return true
            }
        }
        return controller.children.contains(where: containsFullScreenCodeViewer)
    }

    private static func dismissCoveringPresentedDocumentOverlay(
        from root: UIViewController?,
        animated: Bool
    ) async {
        guard let root,
              coveringPresentedDocumentOverlay(from: root) != nil,
              let presenter = root.presentedViewController?.presentingViewController else {
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            presenter.dismiss(animated: animated) {
                continuation.resume()
            }
        }
    }
}
