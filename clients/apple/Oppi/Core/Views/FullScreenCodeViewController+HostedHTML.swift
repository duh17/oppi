import UIKit

extension FullScreenCodeViewController {
    /// Whether this reader is currently displaying a hosted `oppi-view://` HTML page.
    var isShowingHostedHTML: Bool {
        guard !isShowingSourceForHostedHTML,
              case .html(_, _, _?) = content,
              installedBodyView is HTMLRenderView
        else { return false }
        return true
    }

    /// Reloads a mounted hosted HTML page in place on the same web view and
    /// `oppi-view://` origin, keeping `sessionStorage` and scroll position.
    /// Pass `force: true` to reload even when `html` is unchanged (e.g. when a
    /// sibling asset changed on disk).
    @discardableResult
    func reloadHostedHTMLInPlace(_ html: String, force: Bool = false) -> Bool {
        guard !isShowingSourceForHostedHTML,
              case .html(_, let filePath, let pageContext?) = content,
              let htmlView = installedBodyView as? HTMLRenderView
        else { return false }
        content = .html(content: html, filePath: filePath, pageContext: pageContext)
        htmlView.load(html, force: force)
        return true
    }

    /// Wires a newly installed body: the hosted folder observer and the back gesture.
    func syncHostedPage(on bodyView: any ReaderBody) {
        syncHostedFolderObserver(on: bodyView)
        syncContentPopGesture(onScreen: viewIfLoaded?.window != nil)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        syncContentPopGesture(onScreen: false)
    }

    /// A parent that swaps this reader out sends no appearance change.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil { syncContentPopGesture(onScreen: false) }
    }

    /// A hosted page on screen gets every drag that starts mid-page: the navigation
    /// controller's full-width back gesture (`interactiveContentPopGestureRecognizer`)
    /// stays off while it shows, so a left-to-right drag on a canvas does not leave the
    /// page. The screen-edge back swipe keeps working. `contentPopSuppressedNavigation`
    /// remembers whose gesture to turn back on when the page goes.
    func syncContentPopGesture(onScreen: Bool) {
        let navigation = onScreen && isShowingHostedHTML ? navigationController : nil
        guard navigation !== contentPopSuppressedNavigation else { return }
        contentPopSuppressedNavigation?.interactiveContentPopGestureRecognizer?.isEnabled = true
        navigation?.interactiveContentPopGestureRecognizer?.isEnabled = false
        contentPopSuppressedNavigation = navigation
    }

    func syncHostedFolderObserver(on bodyView: (any ReaderBody)?) {
        guard let htmlView = bodyView as? HTMLRenderView else { return }
        if onHostedFolderChanged != nil {
            htmlView.onHostedFolderChanged = { [weak self] in
                self?.onHostedFolderChanged?()
            }
        } else {
            htmlView.onHostedFolderChanged = nil
        }
        htmlView.onInternetPermissionChanged = { [weak self] in
            self?.refreshHostedHTMLMenu()
        }
    }

    /// Document-level … menu actions exported when `.contentOnly` lets the embedding viewer own the bar.
    var barDocumentActions: [UIMenuElement] { hostedHTMLMenuActions }

    /// Rebuilds bar items and … menu after hosted HTML state changes (e.g. Allow Internet).
    func refreshHostedHTMLMenu() {
        guard isViewLoaded, let host = contentHostController else { return }
        installRightBarItems(on: host, palette: bodyThemeID.palette)
    }

    /// Menu action for granting a hosted HTML page direct internet access for this view's lifetime.
    var hostedHTMLMenuActions: [UIMenuElement] {
        guard isShowingHostedHTML, let htmlView = installedBodyView as? HTMLRenderView else {
            return []
        }
        if htmlView.isInternetAllowed {
            let allowed = UIAction(
                title: String(localized: "Internet Allowed"),
                image: UIImage(systemName: "globe"),
                attributes: .disabled,
                state: .on
            ) { _ in }
            allowed.accessibilityIdentifier = "fileViewer.menu.internetAllowed"
            return [UIMenu(options: .displayInline, children: [allowed])]
        }
        let allow = UIAction(
            title: String(localized: "Allow Internet"),
            image: UIImage(systemName: "globe")
        ) { [weak htmlView] _ in
            htmlView?.requestAllowInternetFromMenu()
        }
        allow.accessibilityIdentifier = "fileViewer.menu.allowInternet"
        return [UIMenu(options: .displayInline, children: [allow])]
    }
}
