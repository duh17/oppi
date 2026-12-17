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

    func syncHostedFolderObserver(on bodyView: (any ReaderBody)?) {
        guard let htmlView = bodyView as? HTMLRenderView else { return }
        if onHostedFolderChanged != nil {
            htmlView.onHostedFolderChanged = { [weak self] in
                self?.onHostedFolderChanged?()
            }
        } else {
            htmlView.onHostedFolderChanged = nil
        }
    }
}
