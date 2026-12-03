import Testing
import UIKit
@testable import Oppi

@Suite("Chat now-playing drawer layout")
@MainActor
struct ChatNowPlayingDrawerLayoutTests {
    /// The expanded now-playing drawer in an iPhone chat's footer is as tall as its title,
    /// lyric line, and transport, never the room between the composer and the navigation bar.
    /// Its height must follow from its content alone: where it was ambiguous, Auto Layout kept
    /// whatever height an earlier pass left (a dropped keyboard, an animation), and the drawer
    /// stretched to most of the screen.
    @Test("the expanded drawer hugs its content in an iPhone chat")
    func expandedDrawerHugsItsContent() async throws {
        let sessionId = "now-playing-drawer-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        let session = makeTestSession(id: sessionId, status: .ready)
        connection.sessionStore.upsert(session)
        connection.audioPlayer.setSessionContext(session)
        connection.audioPlayer._setPlaybackStateForTesting(playing: "voice-1", loading: nil)
        connection.audioPlayer._setNowPlayingItemTitleForTesting("Voice reply")
        defer { connection.audioPlayer._setPlaybackStateForTesting(playing: nil, loading: nil) }

        let appRoot = makeTestAppRoot()
        let chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: SceneNavigation())
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "the drawer test needs the test host's window scene"
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.traitOverrides.appRootEnvironment = appRoot
        window.traitOverrides.horizontalSizeClass = .compact
        window.rootViewController = UINavigationController(rootViewController: chat)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        chat.toggleNowPlayingDrawer()
        var drawer: ChatNowPlayingDrawerView?
        let shown = await waitForMainActorCondition(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            drawer = timelineFirstView(ofType: ChatNowPlayingDrawerView.self, in: chat.view)
            guard let drawer else { return false }
            return !sequence(first: drawer as UIView, next: \.superview).contains(where: \.isHidden)
                && drawer.bounds.width > 0
        }
        let shownDrawer = try #require(drawer)
        try #require(shown, "the now-playing drawer never showed")

        // Let the engine take any other solution it has for the drawer's views.
        for view in sequence(state: [shownDrawer as UIView], next: { queue -> UIView? in
            guard !queue.isEmpty else { return nil }
            let view = queue.removeFirst()
            queue += view.subviews
            return view
        }) where view.hasAmbiguousLayout {
            view.exerciseAmbiguityInLayout()
        }
        window.layoutIfNeeded()

        let content = shownDrawer.systemLayoutSizeFitting(
            CGSize(width: shownDrawer.bounds.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        // Title, "No lyrics", and the transport in 12pt insets: well under a third of the screen.
        #expect(content < 250, "the drawer's content measured \(content)pt")
        #expect(
            abs(shownDrawer.bounds.height - content) <= 1,
            "the drawer is \(shownDrawer.bounds.height)pt tall around \(content)pt of content"
        )
    }
}
