import Testing
import UIKit
@testable import Oppi

/// The share sheet's redaction switches and the one model the chat and the
/// sheet edit. This is the binding `ChatRoutesUITests`'
/// `testShareSheetRefreshesItsPreviewAndKeepsThePolicy` asserted through a
/// synthetic tap; here it is the switch's own action and the sheet's own
/// update pass, so nothing depends on where a tap lands while the panel opens.
@Suite("Share session redaction sheet")
@MainActor
struct ShareSessionRedactionSheetTests {
    @Test func aRedactionSwitchWritesThePolicyAndFollowsOneChangedElsewhere() async throws {
        let before = AppPreferences.Share.redactionPolicy
        defer { AppPreferences.Share.setRedactionPolicy(before) }
        AppPreferences.Share.setRedactionPolicy(.recommended)

        let review = ShareSessionRedactionReview()
        let sheet = ShareSessionRedactionViewController(
            review: review,
            isSharing: { false },
            onRefresh: {},
            onShare: {},
            onCancel: {}
        )
        let window = try show(sheet)
        defer { hideTestWindow(window) }

        let shown = await waitForMainActorCondition {
            sheet.updatePropertiesIfNeeded()
            sheet.view.layoutIfNeeded()
            return toggle(in: sheet.view, labelled: "Email Addresses") != nil
        }
        #expect(shown)
        let emails = try #require(toggle(in: sheet.view, labelled: "Email Addresses"))
        #expect(emails.isOn, "the sheet opens on the remembered policy")

        emails.setOn(false, animated: false)
        emails.sendActions(for: .valueChanged)
        #expect(review.policy.emails == false, "the switch writes the shared policy")
        #expect(AppPreferences.Share.redactionPolicy.emails == false, "and the remembered one")

        // One owner: a policy the chat changes while the sheet is up moves the
        // switch on the sheet's next pass.
        review.policy.emails = true
        sheet.updatePropertiesIfNeeded()
        #expect(emails.isOn, "the switch follows the policy it does not own")
    }

    private func show(_ sheet: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: sheet)
        window.makeKeyAndVisible()
        sheet.view.layoutIfNeeded()
        return window
    }

    /// The row's trailing accessory: the switch the sheet keeps across passes.
    private func toggle(in view: UIView, labelled label: String) -> UISwitch? {
        if let toggle = view as? UISwitch, toggle.accessibilityLabel == label { return toggle }
        return view.subviews.lazy.compactMap { toggle(in: $0, labelled: label) }.first
    }
}
