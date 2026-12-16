import UIKit

/// The shared `UITextViewDelegate` for timeline text: a link tap opens through
/// Oppi rather than UIKit's default, a link long-press offers Oppi's link
/// actions, and a selection gets its review-comment edit-menu actions. Each
/// site passes only what differs: how links classify, whether menus are
/// customized, how a web link shares, and its selection menu.
///
/// `UITextView.delegate` is weak, so the owning view holds this strongly.
@MainActor
final class TimelineTextLinkDelegate: NSObject, UITextViewDelegate {
    typealias LinkClassifier = @MainActor (URL) -> AppOpenRequest?
    typealias EditMenuBuilder = @MainActor (UITextView, NSRange, [UIMenuElement]) -> UIMenu?
    typealias WebLinkSharer = @MainActor (URL, UITextView?) -> Void

    private let classify: LinkClassifier
    private let requestForTap: LinkClassifier
    private let offersLinkMenu: Bool
    private let shareWebLink: WebLinkSharer
    private let editMenu: EditMenuBuilder

    /// Set by an extension surface whose host opens its own links.
    var linkOpenHandler: ((URL) -> Bool)?

    init(
        classifyLink: @escaping LinkClassifier,
        requestForTap: LinkClassifier? = nil,
        offersLinkMenu: Bool = true,
        linkOpenHandler: ((URL) -> Bool)? = nil,
        shareWebLink: @escaping WebLinkSharer = { url, sourceView in
            FileSharePresenter.share(url, sourceView: sourceView)
        },
        editMenu: @escaping EditMenuBuilder
    ) {
        self.classify = classifyLink
        self.requestForTap = requestForTap ?? classifyLink
        self.offersLinkMenu = offersLinkMenu
        self.linkOpenHandler = linkOpenHandler
        self.shareWebLink = shareWebLink
        self.editMenu = editMenu
    }

    /// Classify a URL for tap/long-press behavior. Exposed for testing.
    func classifyLink(_ url: URL) -> AppOpenRequest? {
        classify(url)
    }

    func primaryAction(
        for url: URL,
        from textView: UITextView,
        defaultAction: UIAction
    ) -> UIAction? {
        let request = requestForTap(url)
        if let linkOpenHandler, let request {
            // An extension surface's host opens its own links; anything it
            // declines still goes to the app's opener.
            return UIAction { _ in
                guard !linkOpenHandler(url) else { return }
                AppRootEnvironment.near(textView)?.opener.follow(request)
            }
        }
        return MarkdownLinkInteractionSupport.primaryAction(
            for: request,
            from: textView,
            defaultAction: defaultAction
        )
    }

    /// The architecture guard (`timeline-text-link-interception`,
    /// `dev/architecture-client.md`) requires every timeline text view to
    /// answer a link tap through Oppi rather than UIKit's default, even code,
    /// which draws no links of its own.
    func textView(
        _ textView: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
    ) -> UIAction? {
        guard case let .link(url) = textItem.content else { return defaultAction }
        return primaryAction(for: url, from: textView, defaultAction: defaultAction)
    }

    func textView(
        _ textView: UITextView,
        menuConfigurationFor textItem: UITextItem,
        defaultMenu: UIMenu
    ) -> UITextItem.MenuConfiguration? {
        guard offersLinkMenu, case let .link(url) = textItem.content else {
            return UITextItem.MenuConfiguration(menu: defaultMenu)
        }
        return MarkdownLinkInteractionSupport.menuConfiguration(
            for: classify(url),
            defaultMenu: defaultMenu,
            textView: textView,
            shareWebLink: shareWebLink
        )
    }

    func textView(
        _ textView: UITextView,
        editMenuForTextIn range: NSRange,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        editMenu(textView, range, suggestedActions)
    }
}
