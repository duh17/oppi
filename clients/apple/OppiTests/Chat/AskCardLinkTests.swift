import Foundation
import Testing
import UIKit

@testable import Oppi

/// An MCP server's URL-mode question on the Ask card: the address is named and shown whole, a
/// look-alike host warns, and Open in Browser opens it in a browser the app cannot read before
/// the card answers `confirmed`. Nothing here fetches the address.
@Suite("Ask card link")
@MainActor
struct AskCardLinkTests {
    private static let url = "https://bank.example/connect?state=abc"

    private static func request(_ url: String = url) throws -> AskRequest {
        let wire = ExtensionUIRequest(
            id: "link-1",
            sessionId: "session-1",
            method: "confirm",
            title: "Asked by the MCP server \"bank\"",
            message: "Open this page to connect your Example Bank account.",
            timeout: 60_000,
            url: url
        )
        return try #require(wire.askRequest)
    }

    private static func card(_ request: AskRequest, window: UIWindow) -> AskCardViewController {
        let card = AskCardViewController()
        window.rootViewController = card
        window.isHidden = false
        card.apply(
            request: request,
            currentPage: 0,
            answers: [:],
            submittedRequestID: nil,
            responseFailed: false,
            isCollapsed: false,
            colors: .placeholder,
            reduceMotion: true
        )
        window.layoutIfNeeded()
        return card
    }

    private static func find<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        var found: [T] = []
        if let match = view as? T { found.append(match) }
        for child in view.subviews { found += find(type, in: child) }
        return found
    }

    private static func label(_ identifier: String, in view: UIView) -> UILabel? {
        find(UILabel.self, in: view).first { $0.accessibilityIdentifier == identifier }
    }

    @Test("A URL question offers one Open in Browser choice and keeps the host and the whole address")
    func offersOneOpenInBrowserChoice() throws {
        let request = try Self.request()
        #expect(request.questions.count == 1)
        let question = try #require(request.questions.first)
        #expect(question.options.map(\.label) == ["Open in Browser"])
        #expect(question.options.map(\.value) == [ExtensionUIRequest.confirmValue])
        let link = try #require(request.link)
        #expect(link.host == "bank.example")
        #expect(link.address == Self.url)
        #expect(link.warning == nil)
        // The tap is the consent: it answers confirmed, and Ignore answers cancelled (declined).
        #expect(
            request.responsePayload(from: [question.id: .single(ExtensionUIRequest.confirmValue)])
                == ExtensionUIResponsePayload(confirmed: true)
        )
        #expect(request.responsePayload(from: [:]) == .cancelled)
    }

    @Test("A confirm without a usable address keeps the plain Confirm and Cancel")
    func confirmWithoutAddressStaysPlain() throws {
        for url in [nil, "not a url", "ftp://bank.example/connect"] {
            let wire = ExtensionUIRequest(
                id: "c",
                sessionId: "s",
                method: "confirm",
                title: "Delete the draft?",
                message: "This cannot be undone.",
                url: url
            )
            let request = try #require(wire.askRequest)
            #expect(request.link == nil)
            #expect(request.questions.first?.options.map(\.label) == ["Confirm", "Cancel"])
        }
    }

    @Test("A Punycode host warns that it can disguise another site")
    func punycodeHostWarns() throws {
        let punycode = try Self.request("https://xn--bnk-jra.example/connect")
        let warning = try #require(punycode.link?.warning)
        #expect(warning.contains("Punycode"))
        // The address is still shown exactly as sent, warning or not.
        #expect(punycode.link?.address == "https://xn--bnk-jra.example/connect")
        #expect((try Self.request()).link?.warning == nil)
    }

    @Test("The card names the host, shows the whole address, and warns on a look-alike")
    func cardShowsHostAddressAndWarning() throws {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let card = Self.card(try Self.request("https://xn--bnk-jra.example/connect"), window: window)
        let host = try #require(Self.label(AskLinkRowView.hostAccessibilityIdentifier, in: card.view))
        let address = try #require(
            Self.label(AskLinkRowView.addressAccessibilityIdentifier, in: card.view)
        )
        let warning = try #require(
            Self.label(AskLinkRowView.warningAccessibilityIdentifier, in: card.view)
        )
        #expect(host.text == "xn--bnk-jra.example")
        #expect(address.text == "https://xn--bnk-jra.example/connect")
        #expect(warning.text?.contains("Punycode") == true)
        #expect(warning.isHidden == false)
        hideTestWindow(window)
        window.rootViewController = nil
    }

    @Test("Open in Browser hands the address to the app's opener, then answers confirmed")
    func openInBrowserDeliversConsentLinkThenConfirms() async throws {
        // The recorder stands in for the app's open owner: what matters here is that the card
        // asks for a consent link (Safari's sheet, never the read-able browser pane) and only
        // answers afterwards.
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        let request = try Self.request()
        let card = AskCardViewController()
        window.rootViewController = card
        card.apply(
            request: request,
            currentPage: 0,
            answers: [:],
            submittedRequestID: nil,
            responseFailed: false,
            isCollapsed: false,
            colors: .placeholder,
            reduceMotion: true
        )
        var submitted: [String: AskAnswer]?
        card.onSubmit = { answers, completion in
            submitted = answers
            completion(.completed)
        }
        window.layoutIfNeeded()
        let row = try #require(
            Self.find(AskOptionChoiceRowView.self, in: card.view).first,
            "The card should offer one option row"
        )
        row.onTap?()

        #expect(recorder.requests == [.consentLink(try #require(URL(string: Self.url)))])
        let confirmed = try #require(submitted, "The card should answer once it opened the page")
        #expect(
            request.responsePayload(from: confirmed)
                == ExtensionUIResponsePayload(confirmed: true)
        )
        hideTestWindow(window)
        window.rootViewController = nil
    }
}
