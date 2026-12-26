import Testing
import UIKit
@testable import Oppi

@Suite("Application notices", .serialized)
@MainActor
struct ContentViewNoticeTests {

    @Test("notices have a neutral title")
    func noticeUsesNeutralTitle() async throws {
        let root = makeTestAppRoot()
        let connection = root.coordinator.activeConnection
        let host = AppRootModalsHost(root: root)
        // A window on the test host's scene: a scene-less window never runs `updateProperties`.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            connection.extensionToast = nil
            window.isHidden = true
        }
        host.view.layoutIfNeeded()
        await Task.yield()
        let message = "Could not send this message"
        connection.extensionToast = message
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if labelTexts(in: window).contains("Extension") || labelTexts(in: window).contains("Notice") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let labels = labelTexts(in: window)
        try #require(host.presentedViewController != nil, "The app root did not present its notice")
        #expect(labels.contains("Notice"), "The sheet has no neutral title: \(labels)")
        #expect(labels.contains(message), "The notice must show its message: \(labels)")
        #expect(!labels.contains("Extension"))
    }

    private func labelTexts(in view: UIView) -> [String] {
        let ownText = (view as? UILabel).flatMap(\.text).map { [$0] } ?? []
        return ownText + view.subviews.flatMap { labelTexts(in: $0) }
    }

    /// A few words over whatever the window shows: no sheet, gone by themselves or by Dismiss, a newer one in its place.
    @Test("a link that opened nothing says so without a sheet")
    func briefNoticeGoesByItself() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var over: [CheckedContinuation<Void, Never>] = []
        let presenter = BriefNoticePresenter(environment: NoticeTimerEnvironment(
            sleep: { _ in await withCheckedContinuation { over.append($0) } },
            isAssistiveTechnologyRunning: { false }
        ))

        presenter.show("a.md was not found", in: window)
        presenter.show("b.md was not found", in: window)
        #expect(labelTexts(in: window).filter { $0.contains("found") } == ["b.md was not found"])
        #expect(window.rootViewController?.presentedViewController == nil)
        window.layoutIfNeeded()
        let notice = try #require(window.subviews.first { $0.accessibilityIdentifier == "notice.brief" })
        #expect(window.bounds.contains(notice.frame) && notice.frame.height >= 44, "off the screen: \(notice.frame)")
        #expect(await waitForMainActorCondition { over.count == 2 })
        over.forEach { $0.resume() }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { labelTexts(in: window).isEmpty })
    }
}
