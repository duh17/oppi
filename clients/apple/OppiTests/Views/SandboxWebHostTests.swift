import Testing
import UIKit
import WebKit

@testable import Oppi

@Suite("Sandbox web host: image profile")
struct SandboxWebHostImageProfileTests {
    @MainActor
    @Test("image profile disables persistent state and JavaScript")
    func imageProfileDisablesPersistentStateAndJavaScript() {
        let configuration = SandboxWebHost.makeImageConfiguration()

        #expect(configuration.websiteDataStore !== WKWebsiteDataStore.default())
        #expect(!configuration.websiteDataStore.isPersistent)
        #expect(configuration.preferences.javaScriptCanOpenWindowsAutomatically == false)
        #expect(configuration.defaultWebpagePreferences.allowsContentJavaScript == false)
        #expect(configuration.mediaTypesRequiringUserActionForPlayback == .all)
        #expect(configuration.userContentController.userScripts.isEmpty)
    }

    @Test("image profile CSP blocks network and script by default")
    func imageProfileCSPBlocksNetworkAndScriptByDefault() {
        let policy = SandboxWebHost.imageContentSecurityPolicy

        #expect(policy.contains("default-src 'none'"))
        #expect(policy.contains("img-src data:"))
        #expect(policy.contains("media-src data:"))
        #expect(!policy.contains("http:"))
        #expect(!policy.contains("https:"))
        #expect(!policy.contains("script-src"))
    }

    @Test("image profile allows only the app's own load", arguments: [
        ("about:blank", WKNavigationType.other, SandboxWebHost.NavigationDecision.allow),
        ("data:image/svg+xml;base64,PHN2Zy8+", .other, .allow),
        ("https://example.com/picture", .linkActivated, .cancel),
        ("about:blank", .linkActivated, .cancel),
        ("https://example.com/files/current?path=/tmp/a.svg", .other, .cancel),
        ("https://example.com/files/current/media-artwork", .other, .cancel),
    ])
    func imageProfileAllowsOnlyTheAppsOwnLoad(
        urlString: String,
        type: WKNavigationType,
        expected: SandboxWebHost.NavigationDecision
    ) {
        let url = testUnwrap(URL(string: urlString))
        #expect(SandboxWebHost.imageNavigationDecision(url: url, navigationType: type) == expected)
    }

    @MainActor
    @Test("image renderer is not inspectable and runs no page scripts")
    func imageRendererIsNotInspectable() {
        let webView = SandboxWebHost.makeImageWebView(WKWebView.init(frame:configuration:))
        #expect(!webView.isInspectable)
        #expect(!webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)
    }

    @MainActor
    @Test("image container loads its page under the image CSP")
    func imageContainerLoadsPageUnderImageCSP() async throws {
        let (container, window) = Self.makeShownContainer()
        defer { window.isHidden = true }
        container.apply(dataURLString: Self.svgDataURL(fill: "#f00"))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { container.isRenderReady })

        let policy = try await container.webViewForTesting.evaluateJavaScript(
            "document.querySelector('meta[http-equiv=\"Content-Security-Policy\"]').content"
        ) as? String
        #expect(policy == SandboxWebHost.imageContentSecurityPolicy)
    }

    @MainActor
    @Test("image container reloads a same-length change to the bytes")
    func imageContainerReloadsSameLengthChange() async throws {
        let first = Self.svgDataURL(fill: "#f00")
        let second = Self.svgDataURL(fill: "#0f0")
        #expect(first.count == second.count && first != second)
        let (container, window) = Self.makeShownContainer()
        defer { window.isHidden = true }
        container.apply(dataURLString: first)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { container.isRenderReady })

        container.apply(dataURLString: second)
        #expect(!container.isRenderReady)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { container.isRenderReady })
        let source = try await container.webViewForTesting.evaluateJavaScript("document.images[0].src") as? String
        #expect(source == second)
    }

    @MainActor
    @Test("image container reloads itself after its web content process ends")
    func imageContainerReloadsAfterProcessEnds() async throws {
        let (container, window) = Self.makeShownContainer()
        defer { window.isHidden = true }
        #expect(container.onLoadFailure == nil)
        container.apply(dataURLString: Self.svgDataURL(fill: "#f00"))
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { container.isRenderReady })

        let webView = container.webViewForTesting
        let delegate = try #require(webView.navigationDelegate)
        delegate.webViewWebContentProcessDidTerminate?(webView)

        #expect(!container.isRenderReady)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { container.isRenderReady })
    }

    @MainActor
    private static func makeShownContainer() -> (AnimatedImageWebContainerView, UIWindow) {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let container = AnimatedImageWebContainerView(frame: window.bounds)
        window.addSubview(container)
        window.isHidden = false
        window.layoutIfNeeded()
        return (container, window)
    }

    /// An SVG whose fill sits more than 128 characters from either end of
    /// its data URL, so two fills of one length differ only in the middle.
    private static func svgDataURL(fill: String) -> String {
        let padding = "<!--\(String(repeating: "x", count: 300))-->"
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\">\(padding)"
            + "<rect width=\"10\" height=\"10\" fill=\"\(fill)\"/>\(padding)</svg>"
        return "data:image/svg+xml;base64,\(Data(svg.utf8).base64EncodedString())"
    }
}
