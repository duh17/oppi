import UIKit

/// A body drawn anew keeps what the person was doing in the old one: their place, selections and focus.
extension FullScreenCodeViewController {
    /// Interaction state owned by a palette-capturing UIKit body. Views are
    /// rebuilt for a theme change, so preserve equivalent descendant state by
    /// stable traversal order before replacing the hierarchy.
    struct BodyInteractionState {
        let scrollOffsets: [CGPoint]
        let selections: [NSRange]
        let firstResponderTextViewIndex: Int?
        let viewportIntent: FullScreenMarkdownViewportIntent?
    }

    /// A place an `update` gave `body`, which takes it once its text is laid out. An update that comes
    /// first starts from it: until then the body stands at the top.
    struct PlaceRestore {
        weak var body: UIView?
        let intent: FullScreenMarkdownViewportIntent?
        let offset: CGPoint?
        var layout: NSKeyValueObservation?
    }

    /// The document was written again where it lives, `old` to `new`: draws `next` in place of it, at the
    /// place the person was reading.
    func update(content next: FullScreenCodeContent, from old: String, to new: String) {
        content = next
        completeRawText = nil
        guard isViewLoaded, let viewController = contentHostController, let body = installedBodyView else { return }
        let unsettled = placeRestore?.body === body ? placeRestore : nil
        var intent = body.viewportIntent ?? unsettled?.intent
        // Text added under the end the person reads must not carry them along to the new end.
        if intent == .tail, let markdown = body as? NativeFullScreenMarkdownBody {
            intent = markdown.currentViewportIntent(edgeSlop: -1)
        }
        intent = intent?.moved(from: old, to: new)
        let offset = intent == nil ? unsettled?.offset ?? shownScrollView(in: body)?.contentOffset : nil
        let state = BodyInteractionState(scrollOffsets: [], selections: [], firstResponderTextViewIndex: nil, viewportIntent: intent)
        let drawn = installBody(on: viewController, focusLineAnchor: false)
        placeRestore = PlaceRestore(body: drawn, intent: intent, offset: offset)
        restoreInteractionState(state, in: drawn, host: viewController.view)
        if let offset, let scrollView = shownScrollView(in: drawn) { scroll(scrollView, of: drawn, to: offset) }
        configureNavigation(on: viewController, palette: bodyThemeID.palette)
    }

    /// What a body without places of its own scrolls: one for long text also holds the hidden views for short.
    private func shownScrollView(in view: UIView) -> UIScrollView? {
        guard !view.isHidden else { return nil }
        return view as? UIScrollView ?? view.subviews.lazy.compactMap { self.shownScrollView(in: $0) }.first
    }

    /// To `offset`, or to the end of what is shorter now, once the text is laid out: a long one is read
    /// off the main thread first, and has no height until then.
    private func scroll(_ scrollView: UIScrollView, of body: UIView, to offset: CGPoint) {
        placeRestore?.layout = scrollView.observe(\.contentSize, options: .initial) { [weak self, weak body] scrollView, _ in
            MainActor.assumeIsolated {
                guard scrollView.contentSize.height > 0 else { return }
                DispatchQueue.main.async {
                    guard let self, let body, self.placeRestore?.body === body else { return }
                    self.placeRestore = nil
                    scrollView.layoutIfNeeded()
                    let insets = scrollView.adjustedContentInset
                    let end = max(-insets.top, scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
                    scrollView.setContentOffset(CGPoint(x: offset.x, y: min(offset.y, end)), animated: false)
                }
            }
        }
    }

    func captureInteractionState(in body: any ReaderBody) -> BodyInteractionState {
        let scrollViews = descendantViews(of: UIScrollView.self, in: body)
        let textViews = descendantViews(of: UITextView.self, in: body)
        return BodyInteractionState(
            scrollOffsets: scrollViews.map(\.contentOffset),
            selections: textViews.map(\.selectedRange),
            firstResponderTextViewIndex: textViews.firstIndex(where: \.isFirstResponder),
            viewportIntent: body.viewportIntent
        )
    }

    func restoreInteractionState(
        _ state: BodyInteractionState,
        in body: any ReaderBody,
        host: UIView
    ) {
        host.setNeedsLayout()
        host.layoutIfNeeded()

        let scrollViews = descendantViews(of: UIScrollView.self, in: body)
        for (scrollView, offset) in zip(scrollViews, state.scrollOffsets) {
            scrollView.setContentOffset(offset, animated: false)
        }

        let textViews = descendantViews(of: UITextView.self, in: body)
        for (textView, selection) in zip(textViews, state.selections) {
            let textLength = (textView.attributedText?.length) ?? (textView.text as NSString?)?.length ?? 0
            let location = min(selection.location, textLength)
            let length = min(selection.length, max(0, textLength - location))
            textView.selectedRange = NSRange(location: location, length: length)
        }
        if let index = state.firstResponderTextViewIndex,
           textViews.indices.contains(index) {
            textViews[index].becomeFirstResponder()
        }
        if let intent = state.viewportIntent {
            body.restoreViewport(intent)
        }

        // Some bodies complete TextKit/WebKit layout on the next run-loop turn.
        // Reapply to the same new body without retaining the retired hierarchy.
        DispatchQueue.main.async { [weak body, weak host] in
            guard let body, let host else { return }
            host.layoutIfNeeded()
            let deferredScrollViews = self.descendantViews(of: UIScrollView.self, in: body)
            for (scrollView, offset) in zip(deferredScrollViews, state.scrollOffsets) {
                scrollView.setContentOffset(offset, animated: false)
            }
            if let intent = state.viewportIntent {
                body.restoreViewport(intent)
            }
        }
    }

    func descendantViews<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
        var matches: [T] = []
        if let match = root as? T {
            matches.append(match)
        }
        for child in root.subviews {
            matches.append(contentsOf: descendantViews(of: type, in: child))
        }
        return matches
    }
}
