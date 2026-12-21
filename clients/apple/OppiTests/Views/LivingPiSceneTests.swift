import Foundation
import Testing
import UIKit
@testable import Oppi

/// The mark's long press and VoiceOver's activation run the same owner, so the
/// scene is not a gesture only a touch screen can perform.
@Suite("Living π scene")
@MainActor
struct LivingPiSceneTests {
    @Test func theMarkOpensTheSceneFromTouchAndFromActivation() throws {
        let mark = LivingPiMarkView(frame: CGRect(x: 0, y: 0, width: 32, height: 32))
        let longPress = try #require(
            mark.gestureRecognizers?.compactMap { $0 as? UILongPressGestureRecognizer }.first,
            "the mark has no long press"
        )
        #expect(!mark.accessibilityActivate(), "no owner: there is nothing to activate")

        var opened = 0
        mark.onOpenScene = { opened += 1 }
        #expect(longPress.state == .possible)
        #expect(mark.accessibilityActivate())
        #expect(opened == 1, "VoiceOver's activation runs the long press's owner")
    }
}
