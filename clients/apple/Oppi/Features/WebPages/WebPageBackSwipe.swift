import UIKit
import WebKit

/// The swipe from the window's very edge over a web page: through the page's own places while it has one to go
/// back to, else the stack's own pop.
///
/// The page hears every touch at the edge as it hears any other. Once one turns out to be a swipe back, the page
/// hears that it was cancelled, so a board drops the stroke it began (`takeTouch`). WebKit's own swipe can't stand
/// here: it leaves out places (`previousPlace`).
@MainActor
final class WebPageBackSwipe: NSObject, UIGestureRecognizerDelegate {
    let pan = UIScreenEdgePanGestureRecognizer()
    private weak var webView: WKWebView?
    private weak var stack: UINavigationController?
    /// The page as it was, which follows the finger, over the plain background.
    private var leaving: (page: UIView, ground: UIView)?

    override init() {
        super.init()
        pan.edges = .left
        pan.addTarget(self, action: #selector(swiped))
        pan.delegate = self
        pan.isEnabled = false
    }

    isolated deinit { watch(nil, in: nil) }

    /// Watches `webView`'s edge, and the pop of the `stack` it is on screen in.
    func watch(_ webView: WKWebView?, in stack: UINavigationController?) {
        if stack !== self.stack {
            self.stack?.interactivePopGestureRecognizer?.removeTarget(self, action: #selector(leaves))
            stack?.interactivePopGestureRecognizer?.addTarget(self, action: #selector(leaves))
            self.stack = stack
        }
        if webView !== self.webView {
            pan.view?.removeGestureRecognizer(pan)
            webView?.addGestureRecognizer(pan)
            self.webView = webView
        }
        pan.isEnabled = webView?.previousPlace != nil
    }

    /// The page's scrolling waits for the swipe, as it does for the stack's pop.
    func gestureRecognizer(_ pan: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard let webView, other is UIPanGestureRecognizer else { return false }
        return other.view?.isDescendant(of: webView) == true
    }

    @objc private func leaves(_ pop: UIGestureRecognizer) {
        if pop.state == .began, let webView { Self.takeTouch(from: webView) }
    }

    @objc private func swiped() {
        guard let webView, let host = webView.superview else { return }
        let moved = max(0, pan.translation(in: host).x)
        switch pan.state {
        case .began:
            Self.takeTouch(from: webView)
            guard let page = webView.snapshotView(afterScreenUpdates: false) else { return }
            let ground = UIView(frame: webView.frame)
            ground.backgroundColor = host.backgroundColor
            page.frame = webView.frame
            host.insertSubview(page, aboveSubview: webView)
            host.insertSubview(ground, aboveSubview: webView)
            leaving = (page, ground)
        case .changed:
            leaving?.page.transform = CGAffineTransform(translationX: moved, y: 0)
        case .ended where leaving != nil && moved + pan.velocity(in: host).x * 0.2 > webView.bounds.width / 2:
            webView.goToPreviousPlace()
            finish(at: webView.bounds.width)
        case .ended, .cancelled, .failed:
            finish(at: 0)
        default: break
        }
    }

    /// Ends the touch for the page: a recognizer switched off cancels what it tracks. WebKit's own take no part in
    /// UIKit's order of who goes first.
    static func takeTouch(from view: UIView) {
        for each in view.gestureRecognizers ?? [] where each.isEnabled && !(each.delegate is WebPageBackSwipe) {
            each.isEnabled = false
            each.isEnabled = true
        }
        view.subviews.forEach(takeTouch)
    }

    private func finish(at end: CGFloat) {
        guard let (page, ground) = leaving else { return }
        leaving = nil
        UIView.animate(withDuration: 0.25, delay: 0, options: .curveEaseOut) {
            page.transform = CGAffineTransform(translationX: end, y: 0)
            // The place before has drawn itself meanwhile.
            if end > 0 { ground.alpha = 0 }
        } completion: { _ in
            page.removeFromSuperview()
            ground.removeFromSuperview()
        }
    }
}

extension WKWebView {
    /// The page's place before this one. Not `canGoBack`: that leaves out a place whose next one the page went to
    /// by itself, as it does once its server has said where a tapped link leads.
    var previousPlace: WKBackForwardListItem? { backForwardList.backItem }

    func goToPreviousPlace() {
        if let previousPlace { go(to: previousPlace) }
    }
}
