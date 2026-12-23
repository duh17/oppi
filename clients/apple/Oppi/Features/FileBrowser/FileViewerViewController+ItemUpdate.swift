import PDFKit
import UIKit

/// How an item's file (`FileBrowserContentSource.item`) gives way to its next version while it is open.
extension FileViewerViewController {
    /// Keeps a picture of the page over its replacement while that draws, so an update in place
    /// shows no empty page.
    func coverReplacement() {
        guard isOnScreen, let cover = pageView.snapshotView(afterScreenUpdates: false) else { return }
        cover.isUserInteractionEnabled = false
        transitionView.addSubview(cover)
        UIView.animate(withDuration: 0.2, delay: 0.3, options: .allowUserInteraction) {
            cover.alpha = 0
        } completion: { _ in
            cover.removeFromSuperview()
        }
    }

    /// Whether the page is free to be replaced, once it is: a replacement would stop a scroll and drop
    /// selected text and an open Find. While one of those two holds it, `nextVersion` says so, and the
    /// person may ask for it all the same. False when the viewer leaves the screen first.
    func waitUntilUnused() async -> Bool {
        func contains(in view: UIView, _ isUsed: (UIView) -> Bool) -> Bool {
            isUsed(view) || view.subviews.contains { contains(in: $0, isUsed) }
        }
        func isMoving(_ view: UIView) -> Bool {
            (view as? UIScrollView).map { $0.isTracking || $0.isDecelerating } == true
        }
        func isSelected(_ view: UIView) -> Bool {
            // A text view keeps its selection after another one takes the focus.
            if let text = view as? UITextView { return text.isFirstResponder && text.selectedRange.length > 0 }
            return (view as? PDFView)?.currentSelection != nil
        }
        while true {
            let isHeld = nextVersion != .wanted && (contains(in: pageView, isSelected)
                || pageView.findableContent?.activeFindInteraction?.isFindNavigatorVisible == true)
            if isHeld { nextVersion = .held }
            guard isHeld || contains(in: pageView, isMoving) else { return !Task.isCancelled }
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return false }
        }
    }

    /// Shows the version held back, though it drops the selection or closes Find.
    func showNextVersion() { nextVersion = .wanted }

    /// The same read may succeed later: the connection dropped, or the server is busy or failed.
    static func isPassing(_ error: Error) -> Bool {
        error is URLError || error is CancellationError || isHTTPError(error, statusCodes: Set(500..<600).union([408, 429]))
    }

    /// A new version could not be read for now (`isPassing`): the one on screen stays, and the new one
    /// is asked for until it comes or the viewer leaves the screen.
    func readItemLater() async {
        guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
        await loadContent()
    }
}
