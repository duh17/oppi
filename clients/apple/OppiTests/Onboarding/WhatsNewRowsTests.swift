import Testing
import UIKit
@testable import Oppi

@Suite("What's New rows")
@MainActor
struct WhatsNewRowsTests {
    @Test func saysWhereAScanBeginsAndWhatAPhoneApproves() {
        let screen = WhatsNewViewController { _ in }
        screen.loadViewIfNeeded()
        screen.updatePropertiesIfNeeded()
        func texts(_ view: UIView) -> [String] {
            ((view as? UILabel)?.text.map { [$0] } ?? []) + view.subviews.flatMap(texts)
        }
        let says = texts(screen.view)
        #expect(says.contains("Tap + beside the message field, then Scan Object, to send a 3D model. Needs an iPhone or iPad with LiDAR."))
        #expect(says.contains("Approve From Your Phone"))
        #expect(says.contains("When an agent asks to be Admin or to make something, approve it in its chat with Face ID or your passcode."))
        #expect(!says.contains("More"))
    }
}
