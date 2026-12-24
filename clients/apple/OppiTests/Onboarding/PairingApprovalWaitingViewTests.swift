import Testing
import UIKit
@testable import Oppi

/// What a device shows while its pairing request waits for a yes on another one.
@Suite("Pairing approval waiting screen")
@MainActor
struct PairingApprovalWaitingViewTests {
    private static let expiresAt: Int64 = 4_102_444_800_000
    private static let compareWords = "Say yes on your computer or on your other device only if it shows this code."

    private static func find<T: UIView>(_ type: T.Type, _ identifier: String, in view: UIView) -> T? {
        if let match = view as? T, match.accessibilityIdentifier == identifier { return match }
        for subview in view.subviews {
            if let match = find(type, identifier, in: subview) { return match }
        }
        return nil
    }

    private func label(_ name: String, in view: UIView) throws -> UILabel {
        try #require(Self.find(UILabel.self, "pairing.waiting.\(name)", in: view))
    }

    @Test("A code shows in groups of three, says when to say yes, and is read digit by digit")
    func showsTheCode() throws {
        let view = PairingApprovalWaitingView()
        view.show(PairingWait(expiresAt: Self.expiresAt, approvalCode: "048213"))

        let code = try label("code", in: view)
        #expect(!code.isHidden)
        #expect(code.text == "048 213")
        #expect(code.accessibilityLabel == "Code 0 4 8 2 1 3")
        #expect(try label("message", in: view).text == Self.compareWords)
    }

    @Test("Each request shows its own code, and one without a code shows none and today's words")
    func showsOnlyThePresentRequest() throws {
        let view = PairingApprovalWaitingView()
        view.show(PairingWait(expiresAt: Self.expiresAt, approvalCode: "482913"))
        view.show(PairingWait(expiresAt: Self.expiresAt, approvalCode: "175306"))
        let code = try label("code", in: view)
        #expect(code.text == "175 306")
        #expect(code.accessibilityLabel == "Code 1 7 5 3 0 6")

        view.show(PairingWait(expiresAt: Self.expiresAt, approvalCode: nil))
        #expect(code.isHidden)
        #expect(code.text == nil)
        #expect(try label("message", in: view).text == "Waiting for approval on your other device")
    }

    @Test("At the largest text on a small iPhone the code is whole and Cancel can be scrolled to")
    func largestTextOnASmallPhone() throws {
        let cover = PairingWaitCoverViewController(
            wait: PairingWait(expiresAt: Self.expiresAt, approvalCode: "482913"), onCancel: {}
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 568)
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        window.rootViewController = cover
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()

        let scroll = try #require(cover.view.subviews.compactMap { $0 as? UIScrollView }.first)
        let content = CGRect(origin: .zero, size: scroll.contentSize)
        for name in ["message", "code", "countdown"] {
            let shown = try label(name, in: cover.view)
            let needed = shown.sizeThatFits(CGSize(width: shown.bounds.width, height: .greatestFiniteMagnitude))
            #expect(shown.bounds.height >= needed.height - 1, "\(name) is cut")
            #expect(content.contains(shown.convert(shown.bounds, to: scroll)), "\(name) is out of reach")
        }
        let cancel = try #require(Self.find(UIButton.self, "pairing.waiting.cancel", in: cover.view))
        #expect(content.contains(cancel.convert(cancel.bounds, to: scroll)))
        #expect(scroll.contentSize.width <= scroll.bounds.width)
    }
}
