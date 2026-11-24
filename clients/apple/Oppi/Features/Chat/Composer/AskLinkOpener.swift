import UIKit

/// Delivers the address an Ask card's person consented to open (an MCP server's URL-mode
/// question) to the app's one open owner. `AppOpener` opens it in a browser Oppi cannot read —
/// Safari's sheet on iOS, the Mac's default browser — and never in Oppi's browser pane, whose web
/// view the app can read. It opens only from the Open in Browser tap, and nothing is fetched first.
@MainActor
enum AskLinkOpener {
    static func open(_ link: AskLink, from screen: UIViewController) {
        let root = AppRootEnvironment.near(screen)
        let opener = root?.opener ?? AppDelegate.opener
        opener?.follow(.consentLink(link.url))
    }
}
