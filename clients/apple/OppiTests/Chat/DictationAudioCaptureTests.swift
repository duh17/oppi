@preconcurrency import AVFoundation
import DictationAudio
import DictationCore
import Foundation
import Testing
@testable import Oppi

/// Oppi's side of the audio kit boundary: the AVAudioSession/HFP route adapter behind
/// `DictationAudioSession` and the capture-engine double shared with the Apple session
/// startup tests. The capture queue, conversion and coordinator tests live in the kit's
/// `DictationAudioTests` target.
@Suite("Dictation audio session")
@MainActor
struct DictationAudioSessionTests {
    #if os(iOS)
    @Test func categoryChangeNotificationDoesNotEndHeadsetRouteSettleWait() async {
        #expect(!OppiDictationAudioSession.shouldCountRouteSettleChange(reason: .categoryChange))
        #expect(OppiDictationAudioSession.shouldCountRouteSettleChange(reason: .routeConfigurationChange))
        #expect(OppiDictationAudioSession.shouldCountRouteSettleChange(reason: .newDeviceAvailable))
        #expect(OppiDictationAudioSession.shouldCountRouteSettleChange(reason: .oldDeviceUnavailable))
        #expect(OppiDictationAudioSession.shouldCountRouteSettleChange(reason: .override))
        #expect(OppiDictationAudioSession.shouldCountRouteSettleChange(reason: nil))

        let center = NotificationCenter()
        let session = OppiDictationAudioSession(notificationCenter: center)
        session._startCountingRouteChangesForTesting()
        defer { session._stopCountingRouteChangesForTesting() }

        // iOS emits .categoryChange (~12 ms after setCategory) before HFP connects; ignore it.
        center.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue,
            ]
        )
        // A real route change posted afterwards is processed in FIFO order on OperationQueue.main.
        center.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue,
            ]
        )

        #expect(await waitForMainActorCondition { session._routeChangeCountForTesting >= 1 })
        #expect(session._routeChangeCountForTesting == 1)
    }

    @Test func routeInfoReportsARouteChangeSinceWaitBegan() async throws {
        let center = NotificationCenter()
        let session = OppiDictationAudioSession(notificationCenter: center)
        let info = try await session.prepareForCapture(
            DictationCaptureFormat(waitForPreferredRoute: true)
        )
        defer { session.captureEnded() }
        #expect(!info.routeChangedSinceWaitBegan())
        center.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue,
            ]
        )
        #expect(await waitForMainActorCondition { session._routeChangeCountForTesting >= 1 })
        #expect(info.routeChangedSinceWaitBegan())
        #expect(info.preferredRoute() == OppiDictationAudioSession.preferredHFPRoute())
        #expect(!session.routeMetadata().isEmpty)
    }
    #endif
}

/// A running microphone without hardware: levels are pushed by the test.
final class FakeCaptureEngine: DictationCaptureEngine {
    let audioLevels: AsyncStream<DictationLevelFrame>
    let continuation: AsyncStream<DictationLevelFrame>.Continuation
    var isRunning: Bool
    let metadata = ["input_ports": "MicrophoneBuiltIn"]
    private(set) var stops: [Bool] = []

    init(isRunning: Bool = true) {
        self.isRunning = isRunning
        (audioLevels, continuation) = AsyncStream.makeStream(of: DictationLevelFrame.self)
    }

    func deliver(level: Float = 0.2) {
        continuation.yield(DictationLevelFrame(level: level))
    }

    func stop(flush: Bool) {
        stops.append(flush)
        isRunning = false
        continuation.finish()
    }
}

/// Runs a real feed's Stop-time flush without a microphone.
final class FeedCaptureEngine: DictationCaptureEngine {
    let audioLevels = AsyncStream<DictationLevelFrame> { $0.finish() }
    let isRunning = true
    let metadata: [String: String] = [:]
    private let feed: any DictationCaptureFeed

    init(feed: any DictationCaptureFeed) {
        self.feed = feed
    }

    func stop(flush: Bool) {
        if flush { feed.flush() }
    }
}
