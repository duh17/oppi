import UIKit
import WebKit

/// WKWebView subclass that adds the Comment actions to the text selection edit menu.
///
/// When the user selects text, the shared Comment (and dictate) actions appear in
/// the edit menu. Chat-scoped routers render the draft composer inline near the
/// web view; fallback routers keep the existing routed composer behavior.
final class ReviewCommentWKWebView: WKWebView {
    typealias CommentTarget = (router: ReviewCommentSelectionRouter, source: ReviewCommentSourceContext)

    /// Who takes a comment now, and the place it names: asked as the menu opens, and again at the tap.
    private var commentTarget: () -> CommentTarget? = { nil }
    /// For a page whose parts are frames: the one text is selected in. Nil where the main frame is all there is.
    private var frameSelection: WebFrameSelection?

    var reviewCommentRouter: ReviewCommentSelectionRouter? { commentTarget()?.router }

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Wire a `ReviewCommentSelectionRouter` for selected-text comments.
    func configureReviewCommentRouter(
        _ router: ReviewCommentSelectionRouter?,
        sourceContext: ReviewCommentSourceContext?
    ) {
        guard let router, let sourceContext else {
            commentTarget = { nil }
            return
        }
        commentTarget = { (router, sourceContext) }
    }

    /// Takes comments on text selected in any frame of the page, outside its text fields, while `target` names who
    /// gets them. Before the first load.
    func takeComments(inAnyFrameFor target: @escaping () -> CommentTarget?) {
        commentTarget = target
        frameSelection = WebFrameSelection(in: configuration.userContentController)
    }

    // MARK: - Edit menu via buildMenu(with:)

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)

        let actions = commentActions
        guard !actions.isEmpty else { return }
        let commentMenu = UIMenu(title: "", options: .displayInline, children: actions)
        builder.insertSibling(commentMenu, beforeMenu: .standardEdit)
    }

    /// What the edit menu gets now; nothing where no one takes a comment.
    var commentActions: [UIAction] {
        if let frameSelection, frameSelection.frame == nil { return [] }
        guard let reviewCommentRouter else { return [] }
        return ReviewCommentSelectionMenuBuilder.commentActions(router: reviewCommentRouter) { [weak self] startsDictation in
            self?.handleCommentAction(startsDictation: startsDictation)
        }
    }

    /// The selected text, read in a content world of its own: the page's script
    /// can replace its own `getSelection`, never this one's.
    func readSelectedText(_ completion: @escaping @MainActor (String?) -> Void) {
        inSelectedFrame("window.getSelection()?.toString() || ''") { completion($0 as? String) }
    }

    private func inSelectedFrame(_ script: String, _ completion: (@MainActor (Any?) -> Void)? = nil) {
        let world = frameSelection == nil ? WKContentWorld.defaultClient : WebFrameSelection.world
        evaluateJavaScript(script, in: frameSelection?.frame, in: world) { completion?(try? $0.get()) }
    }

    private func handleCommentAction(startsDictation: Bool) {
        readSelectedText { [weak self] raw in
            guard let self, let raw else { return }
            let text = ReviewCommentSelectionTextFormatter.normalizedSelectedText(raw)
            guard !text.isEmpty,
                  let (router, sourceContext) = commentTarget() else { return }
            let request = ReviewCommentSelectionRequest(
                selectedText: text,
                source: sourceContext,
                startsDictation: startsDictation
            )
            if router.supportsInlineCommentComposer {
                inSelectedFrame("window.getSelection()?.removeAllRanges()")
                ReviewCommentInlineDraftPresenter.present(
                    sourceView: self,
                    request: request,
                    router: router
                )
            } else {
                router.dispatch(request, presentingViewController: nearestViewController)
            }
        }
    }
}
