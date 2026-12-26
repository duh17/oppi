import UIKit

/// UIScrollView variant for nested horizontal-only tool viewports.
///
/// Expanded tool rows (code/diff/bash unwrapped) need horizontal scrolling,
/// but vertical drags must stay owned by the outer chat timeline collection
/// view so users can always detach from bottom/follow lock.
///
/// This view only begins its pan gesture for clear horizontal intent. Vertical
/// (or near-diagonal) drags are rejected and bubble to the parent timeline.
final class HorizontalPanPassthroughScrollView: UIScrollView {
    private static let horizontalIntentBias: CGFloat = 1.15

    /// Owned terminal rings support browsing/detaching their inner tail.
    /// Code/diff and legacy terminal previews retain outer vertical ownership.
    var allowsVerticalPan = false

    /// Content wider than the view fades out at each edge it continues past,
    /// so it reads as scrollable instead of cut off. An alpha mask, so the
    /// fade works on any background.
    var fadesOverflowingEdges = false {
        didSet { setNeedsLayout() }
    }

    private var edgeFade: CAGradientLayer?

    #if DEBUG
    /// Unit tests cannot synthesize UIKit touch velocity. This seam still runs
    /// through the real nested scroll view's gestureRecognizerShouldBegin path.
    var panVelocityOverrideForTesting: CGPoint?
    /// Hosted tests drive delegate callbacks without a physical touch source.
    var draggingOverrideForTesting: Bool?
    var deceleratingOverrideForTesting: Bool?
    override var isDragging: Bool { draggingOverrideForTesting ?? super.isDragging }
    override var isDecelerating: Bool { deceleratingOverrideForTesting ?? super.isDecelerating }
    #endif

    // A scroll view lays out at every offset change, so the fade follows it.
    override func layoutSubviews() {
        super.layoutSubviews()
        updateEdgeFade()
    }

    private func updateEdgeFade() {
        let width = bounds.width
        let overflow = contentSize.width - width
        guard fadesOverflowingEdges, width > 0, overflow > 1 else {
            if let edgeFade, layer.mask === edgeFade { layer.mask = nil }
            return
        }
        let gradient = edgeFade ?? {
            let gradient = CAGradientLayer()
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            edgeFade = gradient
            return gradient
        }()
        let fade = min(32, width / 4) / width
        let opaque = UIColor.black.cgColor
        let clear = UIColor.clear.cgColor
        let offset = contentOffset.x
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // A scroll view's bounds move with its offset; the mask follows them.
        gradient.frame = bounds
        gradient.colors = [offset > 1 ? clear : opaque, opaque, opaque, offset < overflow - 1 ? clear : opaque]
        gradient.locations = [0, NSNumber(value: Double(fade)), NSNumber(value: Double(1 - fade)), 1]
        layer.mask = gradient
        CATransaction.commit()
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panGestureRecognizer else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }

        guard isScrollEnabled else {
            return false
        }

        #if DEBUG
        let velocity = panVelocityOverrideForTesting ?? panGestureRecognizer.velocity(in: self)
        #else
        let velocity = panGestureRecognizer.velocity(in: self)
        #endif
        guard allowsVerticalPan || Self.shouldBeginHorizontalPan(with: velocity) else {
            return false
        }

        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    static func shouldBeginHorizontalPan(with velocity: CGPoint) -> Bool {
        let vx = abs(velocity.x)
        let vy = abs(velocity.y)

        if vx == 0, vy == 0 {
            // No direction signal yet — don't block begin preemptively.
            return true
        }

        return vx >= vy * horizontalIntentBias
    }
}

/// Non-scrollable UITextView that lets the outer timeline own vertical drags.
///
/// User rows select text for Comment; short done thinking rows enable links.
/// A plain selectable
/// `UITextView` still wants to begin its internal pan gesture even when
/// scrolling is disabled, which prevents the outer chat timeline from entering
/// a user-drag state and can trigger detached-anchor snap-back.
final class VerticalPanPassthroughTextView: UITextView {
    override func copy(_ sender: Any?) {
        guard !copiesWithoutFileIcons() else { return }
        super.copy(sender)
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        if !isScrollEnabled {
            let desiredOffset = CGPoint(
                x: -adjustedContentInset.left,
                y: -adjustedContentInset.top
            )

            if abs(contentOffset.x - desiredOffset.x) > 0.5
                || abs(contentOffset.y - desiredOffset.y) > 0.5 {
                contentOffset = desiredOffset
            }
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, !isScrollEnabled {
            return false
        }

        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}
