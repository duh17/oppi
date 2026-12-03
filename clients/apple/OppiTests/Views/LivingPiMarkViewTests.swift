import Testing
import UIKit
@testable import Oppi

/// The busy spinner's living π (`isBusy`) plays as soon as it shows, drops its
/// job when hidden, and waits while a container above it is hidden.
@Suite("Living π mark", .enabled("the simulator holds loops still") { await MotionPolicy.playsLoops })
@MainActor
struct LivingPiMarkViewTests {
    /// A job is playing: Core Animation holds its keyframes on a block or an elf.
    private func isPlaying(_ mark: LivingPiMarkView) -> Bool {
        mark.layer.sublayers?.contains { $0.animation(forKey: "job") != nil } ?? false
    }

    /// Lets the main run loop turn until `done`, giving up after 5 s.
    private func waitUntil(_ done: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !done(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makeBusyMark() -> LivingPiMarkView {
        let mark = LivingPiMarkView(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        mark.isBusy = true
        return mark
    }

    @Test func busyMarkPlaysWhenShownAndStopsWhenHidden() async {
        // A scene window: Core Animation plays only in a window it renders.
        let window = makeSceneWindow()
        window.isHidden = false
        defer { hideTestWindow(window) }
        let busy = makeBusyMark()

        window.addSubview(busy)
        await waitUntil { isPlaying(busy) }
        #expect(isPlaying(busy), "a busy mark plays as soon as it shows")

        busy.isHidden = true
        #expect(!isPlaying(busy), "hiding it drops its job at once")

        busy.isHidden = false
        await waitUntil { isPlaying(busy) }
        #expect(isPlaying(busy), "shown again, it plays again")
    }

    @Test func busyMarkInAHiddenContainerWaitsUntilTheContainerShows() async throws {
        let window = makeSceneWindow()
        window.isHidden = false
        defer { hideTestWindow(window) }
        let container = UIView(frame: window.bounds)
        container.isHidden = true
        let busy = makeBusyMark()
        container.addSubview(busy)

        window.addSubview(container)
        // The first wake is due at once; one turn of the run loop runs it.
        try await Task.sleep(for: .milliseconds(100))
        #expect(!isPlaying(busy), "a mark under a hidden container plays nothing")

        container.isHidden = false
        await waitUntil { isPlaying(busy) }
        #expect(isPlaying(busy), "it plays once the container shows")
    }
}
