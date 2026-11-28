import Testing
import UIKit
@testable import Oppi

/// The app's phase follows its own window scenes only. The system hosts scenes in the app's
/// process too (Picture in Picture adds a keyboard scene and tears it down), and taking their
/// deactivation for the app's left every live view thinking the app was in the background.
@Suite("AppScenePhase")
@MainActor
struct AppScenePhaseTests {
    @Test func aSceneThatIsNotAnAppWindowLeavesThePhase() {
        let before = AppScenePhase.shared.phase
        for name in [UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification] {
            NotificationCenter.default.post(name: name, object: nil)
        }
        #expect(AppScenePhase.shared.phase == before)
    }
}
