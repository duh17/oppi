import Foundation
import Testing
@testable import Oppi

/// A Live Voice call started the way the app starts every call (`LiveVoiceCallCenter.startCall`),
/// and what happens when the system takes its audio (a phone call, Siri) and hands it back.
@Suite("Live Voice call start and interruptions")
@MainActor
struct LiveVoiceCallStartTests {
    @Test("Denied microphone access fails the call with the reason and opens no channel")
    func deniedMicrophoneOpensNoChannel() async throws {
        let call = CallHarness()
        call.microphone.granted = false

        try #require(call.tap() != nil)

        #expect(await waitForMainActorCondition { call.controller.lastError != nil })
        #expect(call.channel.opened.isEmpty)
        #expect(!call.center.ownsMicrophone)
    }

    @Test("From the tap the starting call holds the mic and shows Connecting; a second start is refused, and End during the permission prompt starts nothing")
    func startingCallHoldsTheMicAndEndsCleanly() async throws {
        let call = CallHarness()
        call.microphone.holdsAnswer = true

        try #require(call.tap() != nil)

        #expect(call.controller.isStarting)
        #expect(call.center.ownsMicrophone)
        #expect(call.center.callStart(serverId: "server-1", sessionId: "sess-2") != .available)
        #expect(call.tap() == nil)
        #expect(call.controller.composerCall?.isConnecting == true)
        #expect(call.controller.composerStatus == "Connecting")

        await call.controller.end()
        call.microphone.answer()

        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(150)) {
            call.channel.opened.isEmpty
        })
        #expect(!call.controller.isStarting)
        #expect(!call.center.ownsMicrophone)
        #expect(call.controller.composerCall == nil)
    }

    @Test("An interruption stops the mic and playback but keeps the server call and its keepalive; its end resumes capture")
    func interruptionPausesThenResumes() async throws {
        let call = CallHarness(keepAliveInterval: .milliseconds(30))
        try await call.start()
        #expect(await waitForMainActorCondition { call.audio.starts == 1 })

        call.audio.interrupt(began: true)

        #expect(call.audio.suspends == 1)
        #expect(call.controller.isLive)
        #expect(call.controller.isOnHold)
        #expect(call.controller.composerStatus == "On Hold")
        call.audio.emit(Data([1, 2]))
        call.channel.emitAudio(Data([3, 4]))
        #expect(call.channel.sentAudio.isEmpty)
        #expect(call.audio.played.isEmpty)
        let keepalivesBefore = call.keepalives
        #expect(await waitForMainActorCondition { call.keepalives > keepalivesBefore + 1 })
        #expect(!call.channel.closed)
        #expect(!call.channel.sent.contains { $0.typeLabel == "voice_call_end" })

        call.audio.interrupt(began: false)

        #expect(await waitForMainActorCondition { call.audio.starts == 2 })
        #expect(!call.controller.isOnHold)
        call.audio.emit(Data([5, 6]))
        #expect(await waitForMainActorCondition { call.channel.sentAudio == [Data([5, 6])] })
    }

    @Test("Back in the foreground, a call left on hold by an interruption whose end never came resumes")
    func foregroundResumesAHeldCall() async throws {
        let call = CallHarness()
        try await call.start()
        #expect(await waitForMainActorCondition { call.audio.starts == 1 })
        call.audio.interrupt(began: true)
        #expect(call.controller.isOnHold)

        call.audio.returnToForeground()

        #expect(await waitForMainActorCondition { call.audio.starts == 2 })
        #expect(!call.controller.isOnHold)
        call.audio.emit(Data([7, 8]))
        #expect(await waitForMainActorCondition { call.channel.sentAudio == [Data([7, 8])] })
    }

    @Test("Back in the foreground while the interruption still holds the audio, the call stays on hold, then resumes at its end")
    func foregroundDuringInterruptionKeepsHold() async throws {
        let call = CallHarness()
        try await call.start()
        #expect(await waitForMainActorCondition { call.audio.starts == 1 })
        call.audio.interrupt(began: true)
        call.audio.startError = NSError(domain: NSOSStatusErrorDomain, code: 561_017_449)

        call.audio.returnToForeground()

        #expect(await waitForMainActorCondition { call.audio.suspends == 2 })
        #expect(call.controller.isOnHold)
        #expect(call.controller.isLive)
        #expect(call.controller.lastError == nil)
        #expect(!call.channel.sent.contains { $0.typeLabel == "voice_call_end" })

        call.audio.startError = nil
        call.audio.interrupt(began: false)
        #expect(await waitForMainActorCondition { call.audio.starts == 2 })
        #expect(!call.controller.isOnHold)
    }

    @Test("When iOS refuses the audio back after an interruption, the call ends on the server and shows why")
    func refusedResumeEndsTheCall() async throws {
        let call = CallHarness()
        try await call.start()
        #expect(await waitForMainActorCondition { call.audio.starts == 1 })

        call.audio.interrupt(began: true)
        call.audio.startError = NSError(
            domain: NSOSStatusErrorDomain,
            code: 561_017_449,
            userInfo: [NSLocalizedDescriptionKey: "Session activation failed"]
        )
        call.audio.interrupt(began: false)

        #expect(await waitForMainActorCondition { call.channel.sent.last?.typeLabel == "voice_call_end" })
        #expect(await waitForMainActorCondition { !call.controller.isLive })
        #expect(call.controller.lastError == "Session activation failed")
        #expect(!call.controller.isOnHold)
        #expect(!call.center.ownsMicrophone)
    }

    @Test("End stops capture and clears the call surface immediately, while refusing a new start until teardown finishes")
    func endStopsCaptureBeforeHangUpSendCompletes() async throws {
        let call = CallHarness()
        try await call.start()
        #expect(await waitForMainActorCondition { call.audio.isCapturing })
        #expect(call.controller.holdsComposer)
        #expect(call.center.ownsMicrophone)

        call.channel.holdsSendType = "voice_call_end"
        let endTask = Task { await call.controller.end() }
        #expect(await waitForMainActorCondition { call.channel.heldSendCount == 1 })

        // Before the stalled hang-up send completes: mic and playback are already stopped and
        // the call surface is cleared, but ownership stays held until teardown completes.
        #expect(!call.audio.isCapturing)
        #expect(call.audio.stops == 1)
        #expect(call.audio.onPCM == nil)
        #expect(!call.controller.holdsComposer)
        #expect(call.controller.composerCall == nil)
        #expect(call.center.currentCall == nil)
        #expect(call.center.ownsMicrophone)
        #expect(call.center.callStart(serverId: "server-1", sessionId: "sess-1") != .available)
        #expect(call.center.callStart(serverId: "server-1", sessionId: "sess-2") != .available)
        #expect(call.tap() == nil)
        #expect(call.center.placeCall(serverId: "server-1", sessionId: "sess-2") == nil)
        call.channel.emitAudio(Data([4, 5]))
        #expect(call.audio.played.isEmpty)

        // A second End joins the in-flight teardown without sending a duplicate hang-up.
        let secondEnd = CompletionFlag()
        let secondEndTask = Task {
            await call.controller.end()
            secondEnd.value = true
        }
        await Task.yield()
        #expect(call.channel.heldSendCount == 1)
        #expect(!secondEnd.value)

        call.channel.releasePendingSends()
        await endTask.value
        await secondEndTask.value
        #expect(secondEnd.value)

        #expect(call.channel.sent.filter { $0.typeLabel == "voice_call_end" }.count == 1)
        #expect(call.channel.closed)
        #expect(!call.center.ownsMicrophone)
        #expect(call.center.callStart(serverId: "server-1", sessionId: "sess-1") == .available)

        let restarted = try #require(call.tap())
        #expect(restarted.isStarting)
        await restarted.end()
        #expect(!restarted.isStarting && !restarted.isLive)
        #expect(!call.center.ownsMicrophone)
    }

    @Test("End while on hold stops audio before the hang-up send completes")
    func endWhileOnHoldStopsAudioBeforeHangUpSendCompletes() async throws {
        let call = CallHarness()
        try await call.start()
        #expect(await waitForMainActorCondition { call.audio.isCapturing })
        call.audio.interrupt(began: true)
        #expect(call.controller.isOnHold)
        let stopsBefore = call.audio.stops

        call.channel.holdsSendType = "voice_call_end"
        let endTask = Task { await call.controller.end() }
        #expect(await waitForMainActorCondition { call.channel.heldSendCount == 1 })

        #expect(!call.audio.isCapturing)
        #expect(call.audio.stops == stopsBefore + 1)
        #expect(call.audio.onPCM == nil)
        #expect(!call.controller.isOnHold)
        #expect(!call.controller.holdsComposer)
        #expect(call.center.ownsMicrophone)

        call.channel.releasePendingSends()
        await endTask.value
        #expect(call.channel.closed)
        #expect(!call.center.ownsMicrophone)
    }
}

/// Tracks whether a task finished, for proving another task waited.
@MainActor
private final class CompletionFlag {
    var value = false
}

/// The microphone permission answer, optionally held while the prompt would be up.
@MainActor
private final class FakeMicrophoneAccess {
    var granted = true
    var holdsAnswer = false
    private var waiting: CheckedContinuation<Void, Never>?

    func ask() async -> Bool {
        if holdsAnswer {
            await withCheckedContinuation { waiting = $0 }
        }
        return granted
    }

    func answer() {
        holdsAnswer = false
        waiting?.resume()
        waiting = nil
    }
}

@MainActor
private final class CallHarness {
    let channel = FakeLiveVoiceCallChannel()
    let audio = FakeLiveVoiceAudioOwner()
    let microphone = FakeMicrophoneAccess()
    let connection = ServerConnection()
    let controller: LiveVoiceCallController
    /// The app's call center, whose one controller is `controller`.
    let center: LiveVoiceCallCenter

    init(keepAliveInterval: Duration = .seconds(10)) {
        let microphone = microphone
        let controller = LiveVoiceCallController(
            channel: channel,
            audio: audio,
            memory: FakeLiveVoiceSessionMemory(),
            serverKey: "server-1",
            clientCallId: "client-call-1",
            keepAliveInterval: keepAliveInterval,
            microphoneAccess: { await microphone.ask() }
        )
        self.controller = controller
        center = LiveVoiceCallCenter { controller }
    }

    var keepalives: Int {
        channel.sent.filter { $0.typeLabel == "voice_call_keepalive" }.count
    }

    /// The Live Voice tap: the app's one start path.
    @discardableResult
    func tap() -> LiveVoiceCallController? {
        center.startCall(serverId: "server-1", sessionId: "sess-1", routeScope: .workspace("ws-1"), using: connection)
    }

    /// Taps Live Voice and runs the call until the server confirms it.
    func start() async throws {
        try #require(tap() != nil)
        try #require(await waitForMainActorCondition { !channel.opened.isEmpty })
        channel.emit(.streamConnected(userName: "owner", serverDictationAvailable: false))
        try #require(await waitForMainActorCondition { channel.sent.map(\.typeLabel) == ["voice_call_start"] })
        channel.emit(.voiceCallState(VoiceCallStateSnapshot(
            callId: "call-1",
            controlSessionId: "sess-1",
            lifecycle: .active,
            frontend: .attached,
            controllerLeaseEpoch: 1,
            controllerLeaseExpiresAt: 30_000,
            eventSeq: 1,
            startedAt: 1_000,
            updatedAt: 2_000,
            delegations: [],
            partialTranscript: nil
        )))
        try #require(await waitForMainActorCondition { controller.isLive && controller.callState?.lifecycle == .active })
    }
}
