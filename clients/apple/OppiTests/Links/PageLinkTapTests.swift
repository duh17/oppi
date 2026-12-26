import Foundation
import Testing
import UIKit
@testable import Oppi

/// The Markdown of a plugin's page is somebody's words, and the server sends it as it is. So what a link in it
/// does is up to the app's one opener: it asks before it pairs, and nothing else a link names happens by itself.
@Suite("A link in a plugin page's Markdown", .serialized)
@MainActor
struct PageLinkTapTests {
    private typealias Screen = PluginScreenCardsTests.Screen

    @MainActor
    private final class Fixture {
        let serverId = "sha256:page-links-\(UUID().uuidString)"
        let root: AppRootEnvironment
        let screen: Screen
        private let scope: TestURLProtocol.RouteScope
        private let confirmsNewServers = AppPreferences.Biometric.isEnabled

        init() async throws {
            scope = TestURLProtocol.routeScope { try mockJSONResponse(status: 404, json: "{}", for: $0) }
            root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "page-links.test"))
            screen = try Screen(undoTime: .seconds(60), root: root)
            screen.window.traitOverrides.appRootEnvironment = root
            root.navigation.window = screen.window
            root.navigation.app.launchPhase = .ready
            root.navigation.app.showOnboarding = false
            root.opener.sceneDidBecomeActive()
            root.opener.launchDidFinish()
            // Off, nothing but the opener itself would ask.
            AppPreferences.Biometric.setEnabled(false)
        }

        func end() {
            AppPreferences.Biometric.setEnabled(confirmsNewServers)
            root.opener.cancelInvitePairing()
            screen.window.rootViewController?.dismiss(animated: false)
            hideTestWindow(screen.window)
            scope.end()
        }

        /// Draws `markdown` as a plugin's page and taps its one link, as a finger does.
        func tapLink(in markdown: String) async throws {
            try await screen.draw(.object(["title": .string("Moon"), "sections": .array([.object(["id": .string("a"), "rows": .array([
                .object(["kind": .string("markdown"), "id": .string("words"), "markdown": .string(markdown)]),
            ])])])]))
            var found: (view: UITextView, url: URL)?
            _ = await screen.shows { [self] in
                found = link()
                return found != nil
            }
            let (view, url) = try #require(found, "no link in \(markdown)")
            let delegate = try #require(view.delegate as? TimelineTextLinkDelegate)
            var byDefault = false
            let action = delegate.primaryAction(for: url, from: view, defaultAction: UIAction { _ in byDefault = true })
            try #require(action).performWithSender(nil, target: nil)
            #expect(!byDefault, "the app answers it, not the system")
        }

        private func link() -> (UITextView, URL)? {
            for view in screen.page.view.descendants(of: UITextView.self) {
                guard let text = view.attributedText else { continue }
                var url: URL?
                text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                    url = url ?? value as? URL ?? (value as? String).flatMap(URL.init(string:))
                }
                if let url { return (view, url) }
            }
            return nil
        }

        var question: UIAlertController? { screen.window.rootViewController?.presentedViewController as? UIAlertController }
        var toast: String? { root.opener.activeConnection.extensionToast }
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    @Test("a pairing link asks for trust however it is written, with Confirm New Servers off too, and pairs nothing without a yes", arguments: [
        "[Moon](oppi://connect?v=3&invite=INVITE)",
        "[Moon](oppi&#58;//connect?v=3&invite=INVITE)",
        "[Moon](OPPI://pair?v=3&invite=INVITE)",
        "[Moon](oppi:///connect?v=3&invite=INVITE)",
        "<oppi://connect?v=3&invite=INVITE>",
        "<a href=\"oppi&#x3a;//connect?v=3&amp;invite=INVITE\">Moon</a>",
    ])
    func aPairingLink(written: String) async throws {
        let fixture = try await Fixture()
        defer { fixture.end() }
        let invite = try PairingCodeEntryTests.signedInvite(host: "review.example.test", pairingToken: "pt_link")
        try await fixture.tapLink(in: written.replacingOccurrences(of: "INVITE", with: invite.envelope))
        #expect(await eventually { fixture.question != nil }, "\(fixture.toast ?? "")")
        let question = try #require(fixture.question)
        #expect(question.title == "Trust This Server?")
        #expect(question.message?.contains("review.example.test") == true)
        let store = fixture.root.coordinator.serverStore
        #expect(!store.isPaired(invite.fingerprint) && store.servers.map(\.id) == [fixture.serverId])
        try await tapAlertAction("trust.cancel", on: question)
        #expect(await eventually { fixture.toast?.contains("nothing was sent") == true }, "\(fixture.toast ?? "")")
        #expect(!store.isPaired(invite.fingerprint) && store.servers.map(\.id) == [fixture.serverId])
    }

    @Test("a link to make a workspace only fills in the form")
    func aWorkspaceLink() async throws {
        let fixture = try await Fixture()
        defer { fixture.end() }
        fixture.root.opener._serverReadyForTesting = { _ in true }
        try await fixture.tapLink(in: "[Moon](oppi&#58;//workspace?path=/srv/moon&name=Moon)")
        #expect(await eventually { fixture.root.navigation.pendingWorkspaceDeepLink?.path == "/srv/moon" }, "\(fixture.toast ?? "")")
    }

    @Test("a link that would run or allow something is refused", arguments: [
        "oppi://terminal/rex?session=session:a&block=block:b&command=ls",
        "oppi://terminal/ssh?command=ls",
        "oppi://approve?id=r1",
        "oppi://unpair?server=a",
        "oppi://session",
        "oppi://file?path=/etc/hosts",
    ])
    func aLinkThatActs(link: String) async throws {
        let fixture = try await Fixture()
        defer { fixture.end() }
        let place = fixture.root.navigation.mainPaneRoute
        try await fixture.tapLink(in: "[Moon](\(link))")
        #expect(await eventually { fixture.toast != nil })
        #expect(fixture.question == nil)
        #expect(fixture.root.navigation.mainPaneRoute == place, "it opened something: \(fixture.toast ?? "")")
    }
}
