import Foundation
import Testing
import UIKit
@testable import Oppi

/// The local home while its saved text cannot be read (the device is locked):
/// nothing can be typed or dictated that the read would later replace, and
/// the text opens once protected data unlocks.
@MainActor
@Suite("Local home locked draft", .serialized, .timeLimit(.minutes(1)))
struct LocalHomeLockedDraftTests {
    @Test("A locked text keeps typing and the mic off until protected data unlocks")
    func lockedTextWaitsForUnlock() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "local-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let draftURL = folder.appending(path: "local-dictation.txt")
        // A folder in the file's place: reading it fails, as a locked file does.
        try FileManager.default.createDirectory(at: draftURL, withIntermediateDirectories: true)

        let app = OppiApp()
        let home = LocalHomeViewController(root: app.root, manager: VoiceInputManager(), draftURL: draftURL)
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "the test needs the test host's window scene"
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: home)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        home.view.layoutIfNeeded()
        home.updatePropertiesIfNeeded()

        let text = try #require(view(in: home.view, id: "localHome.text") as? UITextView)
        let mic = try #require(view(in: home.view, id: "localHome.mic") as? UIButton)
        let status = try #require(view(in: home.view, id: "localHome.status") as? UILabel)
        let empty = try #require(view(in: home.view, id: "localHome.empty"))
        #expect(!text.isEditable, "the locked text can be typed into")
        #expect(!mic.isEnabled, "the mic can dictate into the locked text")
        #expect(status.text == "Unlock to open your text.")
        #expect(empty.isHidden, "the locked text claims to be empty")

        try FileManager.default.removeItem(at: draftURL)
        try "Saved before the lock".write(to: draftURL, atomically: true, encoding: .utf8)
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) {
                home.updatePropertiesIfNeeded()
                return text.text == "Saved before the lock" && text.isEditable
            },
            "the unlock did not open the text: \(String(describing: text.text)), editable \(text.isEditable)"
        )
        #expect(status.text != "Unlock to open your text.", "the status still asks to unlock")
    }

    private func view(in root: UIView, id: String) -> UIView? {
        if root.accessibilityIdentifier == id { return root }
        return root.subviews.lazy.compactMap { view(in: $0, id: id) }.first
    }
}
