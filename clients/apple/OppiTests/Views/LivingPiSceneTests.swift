import Foundation
import Testing
import UIKit
@testable import Oppi

/// The mark's 3D scene: the file ships in the app bundle and RealityKit reads it
/// as an animation, and the mark's long press and VoiceOver's activation run the
/// same owner, so the scene is not a gesture only a touch screen can perform.
@Suite("Living π scene")
@MainActor
struct LivingPiSceneTests {
    @Test func theBundledSceneShipsAndPlaysOnItsOwn() async throws {
        let url = try #require(LivingPiSceneViewController.bundledSceneURL, "the long press has nothing to open")
        #expect(url.pathExtension == "usdz")
        let loaded = try await Model3DLoader.load(fileURL: url)
        #expect(loaded.info.triangleCount > 0, "the scene draws its blocks and elves")
        #expect(!loaded.entity.availableAnimations.isEmpty, "the loop is authored in the file")
    }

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
