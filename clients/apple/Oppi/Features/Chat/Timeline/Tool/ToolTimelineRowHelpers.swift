import UIKit

@MainActor
enum ToolTimelineRowPresentationHelpers {
#if DEBUG
    static var enclosingLayoutInvalidationHookForTesting: (() -> Void)?
    static var forcedEnclosingLayoutInvalidationHookForTesting: ((UICollectionView) -> Void)?
    static var markdownRootInvalidationHookForTesting: ((AssistantMarkdownContentView) -> Void)?
    static var debugNestedLayoutInvalidationCountForTesting = 0
    static func debugResetNestedLayoutInvalidationCountForTesting() {
        debugNestedLayoutInvalidationCountForTesting = 0
    }
    static var anchoredRemeasureHookForTesting: ((UICollectionView, String) -> Void)?
    /// A test's recheck interval for its own collection view's interaction-deferred
    /// invalidations, in place of `interactionRetryIntervalMilliseconds`; nil for any other view.
    static var interactionRetryIntervalHookForTesting: ((UICollectionView) -> Int?)?
    private static var timelineWideInvalidationCountsForTesting: [ObjectIdentifier: Int] = [:]
    static func debugTimelineWideInvalidationCountForTesting(
        _ collectionView: UICollectionView
    ) -> Int {
        timelineWideInvalidationCountsForTesting[ObjectIdentifier(collectionView)] ?? 0
    }
#endif

    @MainActor
    private final class DetachedLayoutViewportAnchor {
        private weak var collectionView: UICollectionView?
        private weak var controller: ChatTimelineController?
        private let itemID: String?
        private let indexPath: IndexPath
        private let relativeY: CGFloat

        init(
            collectionView: UICollectionView,
            controller: ChatTimelineController?,
            itemID: String?,
            indexPath: IndexPath,
            relativeY: CGFloat
        ) {
            self.collectionView = collectionView
            self.controller = controller
            self.itemID = itemID
            self.indexPath = indexPath
            self.relativeY = relativeY
        }

        func restore() {
            guard let collectionView,
                  !ToolTimelineRowPresentationHelpers.isUserInteracting(with: collectionView) else {
                return
            }

            let resolvedIndexPath: IndexPath
            if let controller,
               let itemID,
               let index = controller.currentIDs.firstIndex(of: itemID) {
                resolvedIndexPath = IndexPath(item: index, section: 0)
            } else {
                resolvedIndexPath = indexPath
            }

            guard let attributes = collectionView.layoutAttributesForItem(at: resolvedIndexPath) else {
                return
            }
            _ = TimelineOffsetController.apply(
                targetOffsetY: attributes.frame.minY - relativeY,
                reason: .viewportPreservation,
                collectionView: collectionView,
                scrollController: controller?.scrollController
            )

            if let anchoredCollectionView = collectionView as? AnchoredCollectionView {
                anchoredCollectionView.isDetachedFromBottom = true
                anchoredCollectionView.captureDetachedAnchor()
            }
            controller?.updateScrollState(collectionView, preserveDetachedState: true)
        }
    }

    /// The timeline's row `view` stands in changed its height by itself. Without this a row that does so right after a new
    /// width takes the height it had there before, and measures nothing (`ChatTimelineCachedHeightLayout.unmeasuredHeight`).
    static func rowChangedItself(around view: UIView) {
        let above = sequence(first: view, next: \.superview)
        guard let cell = above.lazy.compactMap({ $0 as? UICollectionViewCell }).first,
              let timeline = above.lazy.compactMap({ $0 as? UICollectionView }).first,
              let layout = timeline.collectionViewLayout as? ChatTimelineCachedHeightLayout,
              let ids = (timeline.delegate as? ChatTimelineController)?.currentIDs,
              let index = timeline.indexPath(for: cell)?.item, ids.indices.contains(index) else { return }
        layout.contentDidChange(for: [ids[index]])
    }

    /// Scrolls the document `view` stands in so far that `rect` of it shows between its bars and above `limit`, the
    /// keyboard's top in the window. In a timeline the reader stays there, as after a drag of their own: neither the
    /// chat's end nor the keyboard's going pulls them away from where they type.
    @MainActor
    static func bringIntoSight(_ rect: CGRect, of view: UIView, above limit: CGFloat?) {
        guard let window = view.window,
              let scrollView = sequence(first: view, next: \.superview).lazy.compactMap({ $0 as? UIScrollView }).first(where: \.isScrollEnabled),
              !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating else { return }
        window.layoutIfNeeded()
        let place = view.convert(rect, to: scrollView).insetBy(dx: 0, dy: -12)
        let seen = scrollView.bounds.inset(by: scrollView.adjustedContentInset)
        let bottom = min(seen.maxY, limit.map { scrollView.convert(CGPoint(x: 0, y: $0), from: window).y } ?? .greatestFiniteMagnitude)
        var move: CGFloat = 0
        if place.maxY > bottom { move = place.maxY - bottom }
        if place.minY < seen.minY + move { move = place.minY - seen.minY }
        guard let timeline = scrollView as? AnchoredCollectionView else {
            if abs(move) > 0.5 { scrollView.contentOffset.y += move }
            return
        }
        let controller = timeline.delegate as? ChatTimelineController
        controller?.scrollController?.detachFromBottomForUserScroll()
        timeline.clearExpandCollapseAnchor()
        timeline.isDetachedFromBottom = true
        if abs(move) > 0.5 {
            _ = TimelineOffsetController.apply(
                targetOffsetY: timeline.contentOffset.y + move, reason: .viewportPreservation, collectionView: timeline,
                scrollController: controller?.scrollController
            )
        }
        timeline.captureDetachedAnchor()
        controller?.updateScrollState(timeline, preserveDetachedState: true)
    }

    @MainActor
    private final class AttachedLayoutTail {
        private weak var collectionView: UICollectionView?
        private weak var controller: ChatTimelineController?

        init(
            collectionView: UICollectionView,
            controller: ChatTimelineController?
        ) {
            self.collectionView = collectionView
            self.controller = controller
        }

        func restore() {
            guard let collectionView,
                  !ToolTimelineRowPresentationHelpers.isUserInteracting(
                    with: collectionView,
                    scrollController: controller?.scrollController
                  ) else {
                return
            }

            let insets = collectionView.adjustedContentInset
            let targetOffsetY = max(
                -insets.top,
                collectionView.contentSize.height - collectionView.bounds.height + insets.bottom
            )
            let didApply = TimelineOffsetController.apply(
                targetOffsetY: targetOffsetY,
                reason: .idleBottomSettle,
                collectionView: collectionView,
                scrollController: controller?.scrollController
            )
            guard didApply || abs(collectionView.contentOffset.y - targetOffsetY) <= 0.5 else {
                return
            }

            controller?.scrollController?.updateNearBottom(true)
            controller?.updateScrollState(collectionView)
        }
    }

    static func presentFullScreenContent(
        _ content: FullScreenCodeContent,
        from sourceView: UIView,
        source: ChatReaderSource? = nil,
        reviewCommentSelectionContext: ReviewCommentSelectionContext? = nil,
        reviewCommentSelectionRouter: ReviewCommentSelectionRouter? = nil,
        reviewCommentSessionId: String? = nil,
        reviewCommentSourceLabel: String? = nil,
        reviewCommentFilePath: String? = nil,
        reviewCommentTimelineItemId: String? = nil
    ) {
        guard let presenter = sourceView.nearestViewController else {
            return
        }
        let reviewContext = reviewCommentSelectionContext
            ?? ReviewCommentSelectionContext(
                router: reviewCommentSelectionRouter,
                sessionId: reviewCommentSessionId,
                sourceLabel: reviewCommentSourceLabel,
                filePath: reviewCommentFilePath,
                timelineItemId: reviewCommentTimelineItemId
            )
        var payload = ChatReaderPayload.document(content: content, reviewCommentSelectionContext: reviewContext)
        payload.source = source
        if ChatReaderOpenLookup.open(payload, from: sourceView) {
            return
        }
        // Markdown readers may open one focused rendered visual. Other viewers
        // stay terminal so repeated taps cannot grow an unbounded modal stack.
        guard canPresentFocusedVisual(from: presenter) else {
            return
        }

        let controller = FullScreenCodeViewController(
            content: content,
            reviewCommentSelectionContext: reviewContext,
            addToChatDestination: FullScreenCodeViewController.capturedAddToChatDestination(
                from: presenter
            )
        )
        FullScreenViewerPresentationPolicy.configureLargePresentation(controller, over: presenter)
        controller.overrideUserInterfaceStyle = ThemeRuntimeState.currentThemeID().preferredColorScheme == .light ? .light : .dark
        guard Router.note(controller, from: presenter) else { return }
        presenter.present(controller, animated: true)
    }

    static func presentFullScreenImage(_ image: UIImage, from sourceView: UIView) {
        guard let presenter = sourceView.nearestViewController else { return }
        let destination = ComposerCanvasDestinationResolver.resolve(from: presenter)
        if ChatReaderOpenLookup.open(
            .image(image),
            from: sourceView
        ) {
            return
        }
        guard !isWithinFullScreenModalContext(presenter) else { return }
        let controller = FullScreenImageViewController.makeSlideDownController(
            image: image,
            prefersFullScreenOverlay: AdaptiveWidth.windowIsWide(sourceView),
            addToChatDestination: destination
        )
        ImagePreviewPresentationCoordinator.present(controller, from: presenter)
    }

    private static func canPresentFocusedVisual(from presenter: UIViewController) -> Bool {
        if let codeViewer = enclosingFullScreenCodeViewController(from: presenter) {
            return codeViewer.allowsFocusedVisualPreview
        }
        return !isWithinFullScreenModalContext(presenter)
    }

    private static func enclosingFullScreenCodeViewController(
        from presenter: UIViewController
    ) -> FullScreenCodeViewController? {
        var current: UIViewController? = presenter
        while let node = current {
            if let codeViewer = node as? FullScreenCodeViewController {
                return codeViewer
            }
            current = node.parent
        }
        var ancestor: UIViewController? = presenter.presentingViewController
        while let node = ancestor {
            if let codeViewer = node as? FullScreenCodeViewController {
                return codeViewer
            }
            ancestor = node.presentingViewController
        }
        return nil
    }

    private static func isWithinFullScreenModalContext(_ presenter: UIViewController) -> Bool {
        var current: UIViewController? = presenter
        while let node = current {
            if node is FullScreenCodeViewController
                || node is FullScreenImageViewController {
                return true
            }
            current = node.parent
        }

        var ancestor: UIViewController? = presenter.presentingViewController
        while let node = ancestor {
            if node is FullScreenCodeViewController
                || node is FullScreenImageViewController {
                return true
            }
            ancestor = node.presentingViewController
        }

        if let presented = presenter.presentedViewController {
            if presented is FullScreenCodeViewController
                || presented is FullScreenImageViewController {
                return true
            }
            if let nav = presented as? UINavigationController,
               nav.viewControllers.contains(where: {
                   $0 is FullScreenCodeViewController
                       || $0 is FullScreenImageViewController
                       || $0 is FullScreenImageViewController
               }) {
                return true
            }
        }

        return false
    }

    /// Clear any streaming self-sizing cache on the enclosing timeline cell.
    ///
    /// Assistant rows throttle `preferredLayoutAttributesFitting` during
    /// streaming by reusing the last measured height for a short window. When a
    /// markdown update suddenly adds a tall block (code fence, table, image,
    /// mermaid, etc.), that cached compact height must be busted before the
    /// next sizing pass or UIKit can keep the stale height long enough to clip
    /// the new content.
    static func invalidateEnclosingStreamingHeightCache(startingAt sourceView: UIView) {
        var view: UIView? = sourceView
        while let current = view {
            if let cell = current as? SafeSizingCell {
                cell.invalidateStreamingHeightCache()
                cell.setNeedsLayout()
                cell.contentView.setNeedsLayout()
                return
            }
            view = current.superview
        }
    }

    /// Walk up the view hierarchy to find the enclosing UICollectionView and
    /// invalidate its layout so self-sizing cells get re-measured.
    ///
    /// Multiple calls targeting the same collection view within a single
    /// runloop tick are coalesced into one `invalidateLayout + layoutIfNeeded`
    /// pass.  This avoids redundant full-layout cascades when several async
    /// blocks (e.g. from `scheduleHostedRemeasure` and the end-of-`apply`
    /// expanding-transition path) land in the same dispatch drain.
    static func invalidateEnclosingCollectionViewLayout(startingAt sourceView: UIView) {
#if DEBUG
        Self.enclosingLayoutInvalidationHookForTesting?()
#endif
        invalidateEnclosingStreamingHeightCache(startingAt: sourceView)

        let target = enclosingLayoutTarget(startingAt: sourceView)
        if let collectionView = target.collectionView {
            if isUserInteracting(with: collectionView) {
                scheduleInvalidationWhenInteractionEnds(for: collectionView)
                return
            }

            scheduleCoalescedInvalidation(for: collectionView)
            return
        }

        invalidateMarkdownRootIfNeeded(target.markdownRoot)
    }

    /// Force a self-sizing pass for controls that synchronously change their
    /// own height while the user is detached from the bottom. Detached anchors
    /// still preserve the viewport during `layoutSubviews`; this only bypasses
    /// the helper's normal skip for passive snapshot-driven updates.
    static func forceInvalidateEnclosingCollectionViewLayout(
        startingAt sourceView: UIView,
        deferToNextRunLoop: Bool = false
    ) {
        invalidateEnclosingStreamingHeightCache(startingAt: sourceView)

        let target = enclosingLayoutTarget(startingAt: sourceView)
        if let collectionView = target.collectionView {
            // Auto Layout keeps the message's intrinsic height from before the
            // embed resized until told, and the row would measure at that old
            // height again.
            target.markdownRoot?.invalidateIntrinsicContentSize()
            if let reader = collectionView.delegate as? NativeFullScreenMarkdownBody {
                reader.scheduleForcedItemRemeasure(from: sourceView)
                return
            }
            if isUserInteracting(with: collectionView) {
                scheduleForcedInvalidationWhenInteractionEnds(for: collectionView)
                return
            }
            if deferToNextRunLoop {
                scheduleInvalidationAfterCurrentLayout(
                    for: collectionView,
                    allowDetachedAnchorInvalidation: true,
                    preservingViewportAround: sourceView,
                    preserveCurrentViewport: false
                )
                return
            }

            invalidateCollectionViewLayout(
                collectionView,
                allowDetachedAnchorInvalidation: true,
                preservingViewportAround: sourceView
            )
#if DEBUG
            forcedEnclosingLayoutInvalidationHookForTesting?(collectionView)
#endif
            return
        }

        invalidateMarkdownRootIfNeeded(target.markdownRoot)
    }

    /// Walk toward the window, remembering the outermost markdown root.
    /// Collection-view hosts keep the existing self-sizing path; markdown
    /// hosted outside a collection view (an extension surface's viewport) has
    /// no `UICollectionView`, so the walk would otherwise no-op after async
    /// mermaid/LaTeX/image growth and freeze the host's measured height.
    private static func enclosingLayoutTarget(
        startingAt sourceView: UIView
    ) -> (collectionView: UICollectionView?, markdownRoot: AssistantMarkdownContentView?) {
        var view: UIView? = sourceView.superview
        var markdownRoot: AssistantMarkdownContentView?
        while let current = view {
            if let markdown = current as? AssistantMarkdownContentView {
                markdownRoot = markdown
            }
            if let collectionView = current as? UICollectionView {
                return (collectionView, markdownRoot)
            }
            // A segment view the reader parked off its list (render-ahead, a
            // recycled cell) is still the reader's to measure.
            if let reader = current as? NativeFullScreenMarkdownBody {
                return (reader.collectionView, markdownRoot)
            }
            view = current.superview
        }
        return (nil, markdownRoot)
    }

    private static func invalidateMarkdownRootIfNeeded(
        _ markdownRoot: AssistantMarkdownContentView?
    ) {
        guard let markdownRoot else { return }
#if DEBUG
        markdownRootInvalidationHookForTesting?(markdownRoot)
#endif
        markdownRoot.invalidateIntrinsicContentSize()
        markdownRoot.setNeedsLayout()
    }

    // MARK: - Coalesced invalidation

    /// Collection views that already have a coalesced invalidation pending.
    /// Cleared after the async block fires.
    private static var pendingCoalescedInvalidations: Set<ObjectIdentifier> = []

    /// Forced/coalesced invalidations deferred by a caller or received while
    /// the enclosing collection view was already inside `layoutSubviews`.
    /// UIKit aborts when image-driven invalidation re-enters its cell provider
    /// (Build 49/51 chat-timeline SIGABRTs).
    private struct PendingAfterLayoutInvalidation {
        weak var sourceView: UIView?
        var allowDetachedAnchorInvalidation: Bool
        var preserveCurrentViewport: Bool
    }

    private static var pendingAfterLayoutInvalidations: [ObjectIdentifier: PendingAfterLayoutInvalidation] = [:]

    private static func scheduleCoalescedInvalidation(for collectionView: UICollectionView) {
        let identifier = ObjectIdentifier(collectionView)
        guard pendingCoalescedInvalidations.insert(identifier).inserted else {
            // Already scheduled — this call will be covered by the pending pass.
            return
        }
        DispatchQueue.main.async { [weak collectionView] in
            pendingCoalescedInvalidations.remove(identifier)
            guard let collectionView else { return }
            invalidateCollectionViewLayout(collectionView)
        }
    }

    private static func collectionViewIsPerformingLayout(
        _ collectionView: UICollectionView
    ) -> Bool {
        (collectionView as? AnchoredCollectionView)?.isPerformingLayout == true
    }

    private static func scheduleInvalidationAfterCurrentLayout(
        for collectionView: UICollectionView,
        allowDetachedAnchorInvalidation: Bool,
        preservingViewportAround sourceView: UIView?,
        preserveCurrentViewport: Bool
    ) {
        let identifier = ObjectIdentifier(collectionView)
        if var existing = pendingAfterLayoutInvalidations[identifier] {
            existing.allowDetachedAnchorInvalidation =
                existing.allowDetachedAnchorInvalidation || allowDetachedAnchorInvalidation
            existing.preserveCurrentViewport =
                existing.preserveCurrentViewport || preserveCurrentViewport
            if existing.sourceView == nil {
                existing.sourceView = sourceView
            }
            pendingAfterLayoutInvalidations[identifier] = existing
            return
        }

        pendingAfterLayoutInvalidations[identifier] = PendingAfterLayoutInvalidation(
            sourceView: sourceView,
            allowDetachedAnchorInvalidation: allowDetachedAnchorInvalidation,
            preserveCurrentViewport: preserveCurrentViewport
        )
        DispatchQueue.main.async { [weak collectionView] in
            guard let pending = pendingAfterLayoutInvalidations.removeValue(
                forKey: identifier
            ) else {
                return
            }
            guard let collectionView else { return }
            if collectionViewIsPerformingLayout(collectionView) {
                scheduleInvalidationAfterCurrentLayout(
                    for: collectionView,
                    allowDetachedAnchorInvalidation: pending.allowDetachedAnchorInvalidation,
                    preservingViewportAround: pending.sourceView,
                    preserveCurrentViewport: pending.preserveCurrentViewport
                )
                return
            }
            if isUserInteracting(with: collectionView) {
                if pending.allowDetachedAnchorInvalidation {
                    scheduleForcedInvalidationWhenInteractionEnds(for: collectionView)
                } else {
                    scheduleInvalidationWhenInteractionEnds(for: collectionView)
                }
                return
            }
            invalidateCollectionViewLayout(
                collectionView,
                allowDetachedAnchorInvalidation: pending.allowDetachedAnchorInvalidation,
                preservingViewportAround: pending.sourceView,
                preserveCurrentViewport: pending.preserveCurrentViewport
            )
        }
    }

    // MARK: - Interaction-deferred invalidation

    /// The ordinary path rechecks every `interactionRetryIntervalMilliseconds` for at most this
    /// many tries (~2.9 s), then gives up; the forced path starts at the same interval and never
    /// gives up while the interaction lasts.
    static let ordinaryInteractionRetryBudget = 180
    static let interactionRetryIntervalMilliseconds = 16

    private static var pendingInteractionInvalidations: Set<ObjectIdentifier> = []
    private static var pendingForcedInteractionInvalidations: Set<ObjectIdentifier> = []

    private static func interactionRetryInterval(for collectionView: UICollectionView) -> Int {
#if DEBUG
        if let interval = interactionRetryIntervalHookForTesting?(collectionView) {
            return interval
        }
#endif
        return interactionRetryIntervalMilliseconds
    }

    private static func scheduleInvalidationWhenInteractionEnds(for collectionView: UICollectionView) {
        let identifier = ObjectIdentifier(collectionView)
        guard pendingInteractionInvalidations.insert(identifier).inserted else {
            return
        }
        recheckOrdinaryInteractionAndInvalidateWhenIdle(
            collectionView: collectionView,
            identifier: identifier,
            retriesRemaining: ordinaryInteractionRetryBudget
        )
    }

    private static func recheckOrdinaryInteractionAndInvalidateWhenIdle(
        collectionView: UICollectionView,
        identifier: ObjectIdentifier,
        retriesRemaining: Int
    ) {
        guard retriesRemaining > 0 else {
            pendingInteractionInvalidations.remove(identifier)
            return
        }

        guard isUserInteracting(with: collectionView) else {
            pendingInteractionInvalidations.remove(identifier)
            invalidateCollectionViewLayout(collectionView)
            return
        }

        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(interactionRetryInterval(for: collectionView))
        ) { [weak collectionView] in
            guard let collectionView else {
                pendingInteractionInvalidations.remove(identifier)
                return
            }
            recheckOrdinaryInteractionAndInvalidateWhenIdle(
                collectionView: collectionView,
                identifier: identifier,
                retriesRemaining: retriesRemaining - 1
            )
        }
    }

    private static func scheduleForcedInvalidationWhenInteractionEnds(
        for collectionView: UICollectionView
    ) {
        let identifier = ObjectIdentifier(collectionView)
        guard pendingForcedInteractionInvalidations.insert(identifier).inserted else {
            return
        }
        recheckForcedInteractionAndInvalidateWhenIdle(
            collectionView: collectionView,
            identifier: identifier,
            delayMilliseconds: interactionRetryInterval(for: collectionView)
        )
    }

    private static func recheckForcedInteractionAndInvalidateWhenIdle(
        collectionView: UICollectionView,
        identifier: ObjectIdentifier,
        delayMilliseconds: Int
    ) {
        guard isUserInteracting(with: collectionView) else {
            pendingForcedInteractionInvalidations.remove(identifier)
            invalidateCollectionViewLayout(
                collectionView,
                allowDetachedAnchorInvalidation: true,
                preserveCurrentViewport: true
            )
            return
        }

        // Forced media settlement remains pending for the full interaction,
        // but backs off to four checks per second so a long hold or
        // deceleration does not create hot unbounded main-queue work.
        let nextDelayMilliseconds = min(250, delayMilliseconds * 2)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(delayMilliseconds)
        ) { [weak collectionView] in
            guard let collectionView else {
                pendingForcedInteractionInvalidations.remove(identifier)
                return
            }
            recheckForcedInteractionAndInvalidateWhenIdle(
                collectionView: collectionView,
                identifier: identifier,
                delayMilliseconds: nextDelayMilliseconds
            )
        }
    }

    private static func isUserInteracting(
        with collectionView: UICollectionView,
        scrollController: ChatScrollController? = nil
    ) -> Bool {
        let resolvedScrollController = scrollController
            ?? (collectionView.delegate as? ChatTimelineController)?.scrollController
        return resolvedScrollController?.isUserInteracting == true
            || collectionView.isTracking
            || collectionView.isDragging
            || collectionView.isDecelerating
    }

    /// Per collection-view identity so one timeline's `apply`/`layoutSubviews`
    /// re-entry cannot drop a legitimate invalidation on another timeline.
    private static var performingSynchronousLayoutInvalidationIDs: Set<ObjectIdentifier> = []

    private static func beginSynchronousLayoutInvalidation(
        for collectionView: UICollectionView
    ) -> Bool {
        let identifier = ObjectIdentifier(collectionView)
        if performingSynchronousLayoutInvalidationIDs.contains(identifier) {
            #if DEBUG
            debugNestedLayoutInvalidationCountForTesting += 1
            #endif
            return false
        }
        performingSynchronousLayoutInvalidationIDs.insert(identifier)
        return true
    }

    private static func endSynchronousLayoutInvalidation(
        for collectionView: UICollectionView
    ) {
        performingSynchronousLayoutInvalidationIDs.remove(ObjectIdentifier(collectionView))
    }

    /// Publish the installed tapped row's intrinsic size after its viewport
    /// constraint settles. Stable identity resolves the current index and a
    /// missing or off-screen row fails closed.
    private static func remeasureAnchoredItem(
        in collectionView: UICollectionView
    ) {
        guard let anchoredCollectionView = collectionView as? AnchoredCollectionView else {
            return
        }
        anchoredCollectionView.expireExpandCollapseAnchorIfIdentityMissing()
        let generation = anchoredCollectionView.expandCollapseAnchorGeneration
        guard let itemID = anchoredCollectionView.expandCollapseAnchorItemID,
              let controller = collectionView.delegate as? ChatTimelineController,
              let itemIndex = controller.currentIDs.firstIndex(of: itemID),
              let cell = collectionView.cellForItem(
                  at: IndexPath(item: itemIndex, section: 0)
              ),
              beginSynchronousLayoutInvalidation(for: collectionView) else {
            return
        }
        defer { endSynchronousLayoutInvalidation(for: collectionView) }

        cell.contentView.invalidateIntrinsicContentSize()
        collectionView.layoutIfNeeded()
#if DEBUG
        anchoredRemeasureHookForTesting?(collectionView, itemID)
#endif
        if anchoredCollectionView.clearExpandCollapseAnchor(generation: generation),
           anchoredCollectionView.isDetachedFromBottom {
            anchoredCollectionView.captureDetachedAnchor()
        }
    }

    private static func invalidateCollectionViewLayout(
        _ collectionView: UICollectionView,
        allowDetachedAnchorInvalidation: Bool = false,
        preservingViewportAround sourceView: UIView? = nil,
        preserveCurrentViewport: Bool = false
    ) {
        // Block views call this from `apply` / `layoutSubviews`. A nested
        // `invalidateLayout + layoutIfNeeded` re-enters `cellForItem` and
        // overflows the document-reader main-thread stack.
        // Passive snapshot updates skip timeline-wide invalidation while an
        // expand/collapse anchor is active. Publish only the tapped row's
        // intrinsic size; a full invalidation would clear off-screen heights.
        if let anchoredCV = collectionView as? AnchoredCollectionView {
            if anchoredCV.expandCollapseAnchorIP != nil
                || anchoredCV.expandCollapseAnchorItemID != nil {
                remeasureAnchoredItem(in: collectionView)
                return
            }
            if !allowDetachedAnchorInvalidation,
               anchoredCV.isDetachedFromBottom && anchoredCV.detachedAnchorIsActive {
                return
            }
        }

        if collectionViewIsPerformingLayout(collectionView) {
            scheduleInvalidationAfterCurrentLayout(
                for: collectionView,
                allowDetachedAnchorInvalidation: allowDetachedAnchorInvalidation,
                preservingViewportAround: sourceView,
                preserveCurrentViewport: preserveCurrentViewport
            )
            return
        }

        guard beginSynchronousLayoutInvalidation(for: collectionView) else { return }

        let shouldPreserveViewport = preserveCurrentViewport || sourceView != nil
        let viewportAnchor = shouldPreserveViewport
            ? captureDetachedLayoutViewportAnchor(in: collectionView, excluding: sourceView)
            : nil
        let attachedTail = shouldPreserveViewport
            ? captureAttachedLayoutTail(in: collectionView)
            : nil
        defer { endSynchronousLayoutInvalidation(for: collectionView) }
        TimelineRowMotion.layout {
#if DEBUG
            timelineWideInvalidationCountsForTesting[
                ObjectIdentifier(collectionView),
                default: 0
            ] += 1
#endif
            collectionView.collectionViewLayout.invalidateLayout()
            collectionView.layoutIfNeeded()
            if let viewportAnchor {
                viewportAnchor.restore()
            } else {
                attachedTail?.restore()
            }
        }
    }

    private static func captureAttachedLayoutTail(
        in collectionView: UICollectionView
    ) -> AttachedLayoutTail? {
        guard collectionView.window != nil else { return nil }
        let controller = collectionView.delegate as? ChatTimelineController
        let isAttached: Bool
        if let scrollController = controller?.scrollController {
            isAttached = scrollController.isCurrentlyNearBottom
        } else if let anchoredCollectionView = collectionView as? AnchoredCollectionView {
            isAttached = !anchoredCollectionView.isDetachedFromBottom
        } else {
            // Forced invalidation is also used by full-screen document readers.
            // Unknown collection-view hosts must earn bottom attachment from
            // geometry instead of inheriting the chat timeline's attached state.
            isAttached = ToolTimelineRowUIHelpers.isNearBottom(collectionView)
        }
        guard isAttached,
              !isUserInteracting(
                with: collectionView,
                scrollController: controller?.scrollController
              ) else {
            return nil
        }
        return AttachedLayoutTail(collectionView: collectionView, controller: controller)
    }

    private static func captureDetachedLayoutViewportAnchor(
        in collectionView: UICollectionView,
        excluding sourceView: UIView?
    ) -> DetachedLayoutViewportAnchor? {
        let controller = collectionView.delegate as? ChatTimelineController
        let isDetached: Bool
        if let scrollController = controller?.scrollController {
            isDetached = !scrollController.isCurrentlyNearBottom
        } else {
            isDetached = (collectionView as? AnchoredCollectionView)?.isDetachedFromBottom ?? false
        }
        guard isDetached,
              !isUserInteracting(
                with: collectionView,
                scrollController: controller?.scrollController
              ) else {
            return nil
        }

        var sourceAncestor: UIView? = sourceView
        var sourceCell: UICollectionViewCell?
        while let current = sourceAncestor, current !== collectionView {
            if let cell = current as? UICollectionViewCell {
                sourceCell = cell
                break
            }
            sourceAncestor = current.superview
        }
        let sourceIndexPath = sourceCell.flatMap { collectionView.indexPath(for: $0) }
        let visibleRect = CGRect(origin: collectionView.contentOffset, size: collectionView.bounds.size)
        let candidates = collectionView.indexPathsForVisibleItems.compactMap { indexPath -> (IndexPath, UICollectionViewLayoutAttributes)? in
            guard indexPath != sourceIndexPath,
                  let attributes = collectionView.layoutAttributesForItem(at: indexPath),
                  attributes.frame.intersects(visibleRect) else {
                return nil
            }
            return (indexPath, attributes)
        }.sorted { $0.1.frame.minY < $1.1.frame.minY }

        let selected: (IndexPath, UICollectionViewLayoutAttributes)?
        if let sourceIndexPath {
            selected = candidates.first { $0.0.item > sourceIndexPath.item }
                ?? candidates.last { $0.0.item < sourceIndexPath.item }
        } else {
            selected = candidates.first
        }
        guard let selected else { return nil }

        let itemID = controller.flatMap { controller in
            selected.0.item < controller.currentIDs.count
                ? controller.currentIDs[selected.0.item]
                : nil
        }
        return DetachedLayoutViewportAnchor(
            collectionView: collectionView,
            controller: controller,
            itemID: itemID,
            indexPath: selected.0,
            relativeY: selected.1.frame.minY - collectionView.contentOffset.y
        )
    }
}

// MARK: - UI Helpers

@MainActor
enum ToolTimelineRowUIHelpers {
    private static let autoFollowBottomThreshold: CGFloat = 18

    static func clampScrollOffsetIfNeeded(_ scrollView: UIScrollView) {
        let inset = scrollView.adjustedContentInset
        let viewportWidth = max(0, scrollView.bounds.width - inset.left - inset.right)
        let viewportHeight = max(0, scrollView.bounds.height - inset.top - inset.bottom)

        let minX = -inset.left
        let minY = -inset.top
        let maxX = max(minX, scrollView.contentSize.width - viewportWidth + inset.right)
        let maxY = max(minY, scrollView.contentSize.height - viewportHeight + inset.bottom)

        var clamped = scrollView.contentOffset
        clamped.x = min(max(clamped.x, minX), maxX)
        clamped.y = min(max(clamped.y, minY), maxY)

        guard abs(clamped.x - scrollView.contentOffset.x) > 0.5
                || abs(clamped.y - scrollView.contentOffset.y) > 0.5 else {
            return
        }

        scrollView.setContentOffset(clamped, animated: false)
    }

    static func resetScrollPosition(_ scrollView: UIScrollView) {
        let inset = scrollView.adjustedContentInset
        scrollView.setContentOffset(
            CGPoint(x: -inset.left, y: -inset.top),
            animated: false
        )
    }

    static func scrollToBottom(_ scrollView: UIScrollView, animated: Bool) {
        let inset = scrollView.adjustedContentInset
        let viewportHeight = scrollView.bounds.height - inset.top - inset.bottom
        guard viewportHeight > 0 else { return }

        let bottomY = max(
            -inset.top,
            scrollView.contentSize.height - viewportHeight + inset.bottom
        )
        scrollView.setContentOffset(
            CGPoint(x: -inset.left, y: bottomY),
            animated: animated
        )
    }

    /// Settle content size and scroll to bottom without a full TextKit 2
    /// `layoutIfNeeded()` of the expanded `UITextView`.
    ///
    /// Streaming follow-tail used to force scroll-view layout, which created
    /// and destroyed text fragment views for the whole document. Clipped
    /// unwrapped code uses native line-count height; wrapped prose still uses
    /// Core Text at the container width. Then set `contentSize` and offset.
    /// Non-text content still takes the Auto Layout path.
    static func followTail(
        in scrollView: UIScrollView,
        contentLabel: UIView
    ) {
        contentLabel.invalidateIntrinsicContentSize()
        if let textView = contentLabel as? UITextView,
           let height = estimatedTextViewContentHeight(textView, in: scrollView) {
            settleTail(in: scrollView, textView: textView, contentHeight: height)
            return
        }
        scrollView.setNeedsLayout()
        scrollView.layoutIfNeeded()
        scrollToBottom(scrollView, animated: false)
    }

    /// `followTail` for a text view whose content height the caller already
    /// measured with `wrappedTextViewContentHeight` at its width, so the text
    /// is not measured twice in one tick.
    static func followTail(
        in scrollView: UIScrollView,
        textView: UITextView,
        measuredContentHeight: CGFloat
    ) {
        textView.invalidateIntrinsicContentSize()
        settleTail(in: scrollView, textView: textView, contentHeight: measuredContentHeight)
    }

    private static func settleTail(
        in scrollView: UIScrollView,
        textView: UITextView,
        contentHeight: CGFloat
    ) {
        var size = scrollView.contentSize
        if size.width < 1 {
            size.width = max(scrollView.bounds.width, textView.bounds.width, 1)
        }
        size.height = contentHeight
        if abs(scrollView.contentSize.width - size.width) > 0.5
            || abs(scrollView.contentSize.height - size.height) > 0.5 {
            scrollView.contentSize = size
        }
        scrollToBottom(scrollView, animated: false)
    }

    /// Height of a non-scrolling expanded `UITextView` without forcing TextKit
    /// fragment layout.
    ///
    /// Unwrapped clipped code/diff uses NSString native line enumeration (LF,
    /// CRLF, CR, U+2028, U+2029, including a trailing terminator) times the
    /// view font when font and paragraph metrics are uniform across the whole
    /// string. Mixed later runs fall back to Core Text at the TextKit container
    /// width. Wrapped prose always uses that Core Text path.
    /// Returns nil when that width is not yet valid so callers can fall back
    /// to Auto Layout.
    private static func estimatedTextViewContentHeight(
        _ textView: UITextView,
        in scrollView: UIScrollView
    ) -> CGFloat? {
        guard scrollView.bounds.height > 0 else { return nil }
        let inset = textView.textContainerInset
        let text = textView.attributedText ?? NSAttributedString()
        guard text.length > 0 else {
            return max(1, inset.top + inset.bottom)
        }
        if textView.textContainer.lineBreakMode == .byClipping,
           let clippedHeight = clippedUniformLineCountHeight(
            text,
            font: textView.font ?? AppFont.monoMedium,
            inset: inset
           ) {
            return clippedHeight
        }
        let padding = textView.textContainer.lineFragmentPadding
        let containerWidth = textView.textContainer.size.width
        let width: CGFloat
        if containerWidth > 1, containerWidth.isFinite {
            width = containerWidth
        } else if textView.bounds.width > 1 {
            width = max(
                1,
                textView.bounds.width - inset.left - inset.right - (padding * 2)
            )
        } else {
            return nil
        }
        return wrappedTextHeight(text, width: width, inset: inset)
    }

    /// Core Text height of a wrapping text view's text laid out `width` wide
    /// (inside its insets and line fragment padding): the height `followTail`
    /// scrolls by. Unlike `sizeThatFits`, it leaves the view's TextKit 2
    /// layout alone.
    static func wrappedTextViewContentHeight(_ textView: UITextView, width: CGFloat) -> CGFloat {
        let inset = textView.textContainerInset
        let text = textView.attributedText ?? NSAttributedString()
        guard text.length > 0 else {
            return max(1, inset.top + inset.bottom)
        }
        let padding = textView.textContainer.lineFragmentPadding
        return wrappedTextHeight(
            text,
            width: max(1, width - inset.left - inset.right - padding * 2),
            inset: inset
        )
    }

    private static func wrappedTextHeight(
        _ text: NSAttributedString,
        width: CGFloat,
        inset: UIEdgeInsets
    ) -> CGFloat {
        let rect = text.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        return ceil(rect.height) + inset.top + inset.bottom
    }

    /// Fast clipped height when line fragments match the view font. Nil means
    /// the existing Core Text `boundingRect` path must measure instead.
    /// One `longestEffectiveRange` query per relevant attribute must cover the
    /// entire string; this is not a per-glyph walk.
    private static func clippedUniformLineCountHeight(
        _ text: NSAttributedString,
        font: UIFont,
        inset: UIEdgeInsets
    ) -> CGFloat? {
        guard font.lineHeight.isFinite, font.lineHeight > 0 else { return nil }
        let fullRange = NSRange(location: 0, length: text.length)
        if text.containsAttachments(in: fullRange) {
            return nil
        }
        var fontRange = NSRange(location: 0, length: 0)
        let runFont = text.attribute(
            .font,
            at: 0,
            longestEffectiveRange: &fontRange,
            in: fullRange
        ) as? UIFont
        guard fontRange.length == fullRange.length else { return nil }
        if let runFont {
            guard runFont.lineHeight.isFinite,
                  abs(runFont.lineHeight - font.lineHeight) <= 0.5 else {
                return nil
            }
        }
        var paragraphRange = NSRange(location: 0, length: 0)
        let paragraph = text.attribute(
            .paragraphStyle,
            at: 0,
            longestEffectiveRange: &paragraphRange,
            in: fullRange
        ) as? NSParagraphStyle
        guard paragraphRange.length == fullRange.length else { return nil }
        if let paragraph,
           paragraph.lineSpacing != 0
            || paragraph.paragraphSpacing != 0
            || paragraph.paragraphSpacingBefore != 0
            || paragraph.minimumLineHeight > 0
            || paragraph.maximumLineHeight > 0
            || paragraph.lineHeightMultiple > 0 {
            return nil
        }
        let lineCount = nativeLineCount(text.string)
        return ceil(CGFloat(lineCount) * font.lineHeight) + inset.top + inset.bottom
    }

    /// Cocoa line breaks, including a trailing empty line after a terminator.
    private static func nativeLineCount(_ string: String) -> Int {
        let ns = string as NSString
        let length = ns.length
        guard length > 0 else { return 0 }
        var lineCount = 0
        var index = 0
        while index < length {
            ns.getLineStart(
                nil,
                end: &index,
                contentsEnd: nil,
                for: NSRange(location: index, length: 0)
            )
            lineCount += 1
        }
        var end = 0
        var contentsEnd = 0
        ns.getLineStart(
            nil,
            end: &end,
            contentsEnd: &contentsEnd,
            for: NSRange(location: length - 1, length: 0)
        )
        if contentsEnd < end {
            lineCount += 1
        }
        return lineCount
    }

    /// Pure computation of auto-follow state after a render pass.
    ///
    /// Used by strategies that return `ExpandedRenderOutput` — they call this
    /// to determine the new auto-follow flag without side effects.
    ///
    /// Rules:
    /// - First render while streaming: enable
    /// - Streaming continuation: preserve current state (user scroll respected)
    /// - Cell reuse during streaming (non-continuation rerender): re-enable
    /// - Done: disable
    static func computeAutoFollow(
        isStreaming: Bool,
        shouldRerender: Bool,
        wasExpandedVisible: Bool,
        previousRenderedText: String?,
        currentDisplayText: String,
        currentAutoFollow: Bool
    ) -> Bool {
        let isStreamingContinuation = previousRenderedText.map {
            !$0.isEmpty && currentDisplayText.hasPrefix($0)
        } ?? false

        if isStreaming {
            if !wasExpandedVisible || previousRenderedText == nil {
                return true
            } else if !isStreamingContinuation, shouldRerender {
                return true
            }
            return currentAutoFollow
        } else {
            return false
        }
    }

    static func isNearBottom(_ scrollView: UIScrollView) -> Bool {
        let inset = scrollView.adjustedContentInset
        let viewportHeight = scrollView.bounds.height - inset.top - inset.bottom
        guard viewportHeight > 0 else { return true }

        let bottomY = scrollView.contentOffset.y + inset.top + viewportHeight
        let distance = max(0, scrollView.contentSize.height - bottomY)
        return distance <= autoFollowBottomThreshold
    }

    /// Resolve a language badge string to either a language logo (`lang-*` in the asset catalog) or the chat's
    /// drawing for the file's kind.
    static func languageBadgeImage(for badge: String?) -> UIImage? {
        guard let badge, !badge.isEmpty else {
            return nil
        }

        let normalized = badge.lowercased()
        if normalized.contains("⚠︎media") || normalized.contains("media") {
            return .chatIcon(.statusWarning)
        }

        // Check for a custom asset catalog icon first (lang-nodejs, lang-python, etc.)
        let assetMap: [String: String] = [
            "javascript": "lang-nodejs",
            "typescript": "lang-typescript",
            "python": "lang-python",
            "ruby": "lang-ruby",
            "go": "lang-go",
            "rust": "lang-rust",
            "swift": "lang-swift",
            "zig": "lang-zig",
            "markdown": "lang-markdown",
        ]
        if let assetName = assetMap[normalized],
           let image = UIImage(named: assetName) {
            return image
        }

        let kind: IconRole = switch normalized {
        case "sql": .fileData
        case "image": .fileImage
        case "audio": .fileAudio
        case "video": .fileVideo
        default: .fileCode
        }
        return .chatIcon(kind)
    }
}
