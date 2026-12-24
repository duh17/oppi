@preconcurrency import AVFoundation
import Foundation
import Observation

@MainActor
protocol LiveVoiceCallChannel: AnyObject {
    var onInboundAudio: (@MainActor (Data) -> Void)? { get set }
    func open(sessionId: String, routeScope: SessionRouteScope) -> AsyncStream<ServerMessage>
    func send(_ message: ClientMessage) async throws
    func sendAudio(_ pcm: Data) async throws
    func close()
}

struct LiveVoiceCallIdentity: Equatable, Sendable {
    var callId: String
    var clientCallId: String
    var eventSeq: Int
}

/// Remembers the open call per server and session, so a start after the app was closed
/// mid-call rejoins it.
@MainActor
protocol LiveVoiceSessionMemory: AnyObject {
    func callIdentity(forServer serverKey: String) -> LiveVoiceCallIdentity?
    func store(callIdentity: LiveVoiceCallIdentity, forServer serverKey: String)
    func clearCallIdentity(forServer serverKey: String)
}

/// Owns a Live Voice call on one session and its duplex capture. The app's
/// `LiveVoiceCallCenter` holds it, so the call outlives any chat showing it. It does not own
/// the text composer, which shows the call (`holdsComposer`). What the caller says arrives in
/// that session; its agent answers out loud.
@MainActor
@Observable
final class LiveVoiceCallController {
    /// Well inside the server's 30-second controller lease.
    private let keepAliveInterval: Duration

    private(set) var isLive = false
    private(set) var isMuted = false
    private(set) var callState: VoiceCallStateSnapshot?
    /// The call's own state: connecting, listening, the agent's progress, or why the call
    /// failed. What the user is saying is `partialTranscript`.
    private(set) var statusText = "Listening"
    private(set) var lastError: String?
    /// The agent's reply is playing.
    private(set) var isSpeaking = false
    /// The system took the call's audio (a phone call, Siri, an alarm; `setOnHold`): no mic
    /// audio goes out and nothing plays, but the server call and its keepalive go on while the
    /// app runs.
    private(set) var isOnHold = false
    /// From the tap (`beginStart`) until the call's stream opens (`isLive`): the permission
    /// check and the server channel. The call already holds the
    /// microphone and shows Connecting, so a second start or a dictation take is refused.
    private(set) var isStarting = false
    /// From End (`finishCall`) until the hang-up send and socket teardown complete.
    /// Capture and the call surface have already cleared, while `LiveVoiceCallCenter.ownsMicrophone`
    /// still refuses a new call or dictation until teardown finishes.
    private(set) var isEnding = false
    /// When the server first confirmed this call: the call's duration counts from here. Nil
    /// while connecting and once the call ends or fails; a reconnect within the call keeps it.
    private(set) var connectedAt: Date?
    /// Mic and playback levels for the composer's orb; outlives each call's audio.
    @ObservationIgnored let meter = LiveVoiceAudioMeter()

    /// The composer is the call surface while the call is up, and after a failed call until
    /// End, so the reason stays on screen.
    var holdsComposer: Bool { isLive || isStarting || lastError != nil }

    /// What the user is saying right now, before the server sends it as their message.
    var partialTranscript: String {
        callState?.partialTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// The composer's placeholder during a call.
    var composerStatus: String {
        // A dropped frontend outranks the voice; the reply keeps playing.
        guard isLive, callState?.frontend == .attached else {
            return statusText
        }
        if isOnHold { return "On Hold" }
        if isSpeaking { return "Speaking" }
        // Muted replaces only plain listening; the agent's progress still shows.
        if isMuted, statusText == Self.listening { return "Muted" }
        return statusText
    }

    private static let listening = "Listening"

    /// The chat input bar's call surface; nil once the call has let go of the composer.
    var composerCall: ComposerLiveVoiceCall? {
        guard holdsComposer else { return nil }
        return ComposerLiveVoiceCall(
            isLive: isLive || isStarting,
            isConnecting: isStarting || (isLive && callState == nil),
            isMuted: isMuted,
            isSpeaking: isSpeaking,
            status: composerStatus,
            transcript: partialTranscript,
            sentTurnID: callState?.delegations.last?.delegationId,
            meter: meter,
            onToggleMute: { [weak self] in self?.toggleMute() },
            onEnd: { [weak self] in Task { await self?.end() } }
        )
    }

    @ObservationIgnored private var channel: LiveVoiceCallChannel?
    @ObservationIgnored private var audio: LiveVoiceAudioOwning?
    @ObservationIgnored private var memory: LiveVoiceSessionMemory
    @ObservationIgnored private var serverKey: String
    @ObservationIgnored private var clientCallId: String
    @ObservationIgnored private var hasIssuedClientCallId = false
    @ObservationIgnored private var consumeTask: Task<Void, Never>?
    @ObservationIgnored private var keepAliveTask: Task<Void, Never>?
    @ObservationIgnored private var didConfirmCall = false
    @ObservationIgnored private var startSent = false
    /// The failure text of a call the server ended.
    private static let endedText = "Live Voice ended."
    @ObservationIgnored private var pendingRequestId: String?
    /// Request id of an attach that rejoins a call (a remembered one, or this one after the
    /// stream reconnected). Until it answers the lease is unknown, so no keepalive goes out;
    /// if it fails the call is gone and a fresh one starts.
    @ObservationIgnored private var rejoinRequestId: String?
    /// End was pressed before the server confirmed the call: its late snapshot is ended.
    @ObservationIgnored private var endsOrphanedCall = false
    @ObservationIgnored private var startGeneration: UInt64 = 0
    @ObservationIgnored private var startWaiter: StartWaiter?
    @ObservationIgnored private var pendingEndTask: Task<Void, Never>?
    @ObservationIgnored private var captureStarted = false
    /// Whether the microphone may be used; asks the first time.
    @ObservationIgnored private let microphoneAccess: @MainActor () async -> Bool
    /// A channel passed in is kept; otherwise each start binds its connection's own.
    @ObservationIgnored private let bindsServerChannel: Bool
    @ObservationIgnored private var bargeInDetector = LiveVoiceBargeInDetector()
    /// Request id of the barge-in the phone sent after hearing the caller over the reply.
    /// Until its result arrives, call audio is the interrupted reply's (the server answers only
    /// after cancelling it, on the same socket), so it is dropped, not played. Cleared by that
    /// result, success or not, by a new socket (whose media starts fresh), by hold, or by the
    /// call ending.
    @ObservationIgnored private var bargeInRequestId: String?
    /// The server refused the barge-in (a stale lease), so the interrupted
    /// reply keeps streaming. Its audio is dropped until the stream has been quiet for
    /// `LiveVoicePlaybackScheduler.replyGap`, instead of resuming mid-sentence. The time the
    /// last of it was dropped (or the refusal arrived).
    @ObservationIgnored private var refusedReplyHeardAt: TimeInterval?
    @ObservationIgnored private let now: @MainActor () -> TimeInterval
    /// Where a failed call is reported (`failClosed`): the client log, which the server
    /// collects. Without it the phone keeps no record of why a call failed.
    @ObservationIgnored private let logFailure: @MainActor (_ metadata: [String: String]) -> Void

    private struct StartWaiter {
        let generation: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    init(
        channel: LiveVoiceCallChannel? = nil,
        audio: LiveVoiceAudioOwning? = nil,
        memory: LiveVoiceSessionMemory = UserDefaultsLiveVoiceSessionMemory(),
        serverKey: String = "default",
        clientCallId: String = UUID().uuidString,
        keepAliveInterval: Duration = .seconds(10),
        microphoneAccess: @escaping @MainActor () async -> Bool = { await LiveVoiceCallController.hasMicrophoneAccess() },
        now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        logFailure: @escaping @MainActor (_ metadata: [String: String]) -> Void = {
            ClientLog.error("LiveVoice", "Call failed", metadata: $0, flush: true)
        }
    ) {
        self.keepAliveInterval = keepAliveInterval
        self.microphoneAccess = microphoneAccess
        self.now = now
        self.logFailure = logFailure
        bindsServerChannel = channel == nil
        self.channel = channel
        self.audio = audio
        self.memory = memory
        self.serverKey = serverKey
        self.clientCallId = clientCallId
    }

    var isActive: Bool { isLive }

    /// End was pressed before the server confirmed the call; the end goes out when the
    /// confirmation arrives. Whoever replaces this controller keeps it until then.
    var isEndingUnconfirmedCall: Bool { endsOrphanedCall }

    /// The start's synchronous first step (`LiveVoiceCallCenter.startCall`): from here the call
    /// holds the microphone and the composer, connecting.
    func beginStart() {
        startGeneration &+= 1
        isStarting = true
        lastError = nil
        statusText = "Connecting"
    }

    /// Everything that must happen before the call reaches the server: microphone access (a
    /// denied permission opens no channel), the server channel, and quiet, with read-aloud
    /// and any dictation take stopped (cancelling a take deactivates the audio session, which
    /// would cut the call's audio once it runs). False when the call cannot start, or End was
    /// pressed meanwhile.
    func prepareStart(sessionId: String, using connection: ServerConnection) async -> Bool {
        let generation = startGeneration
        var stillStarting: Bool { isStarting && generation == startGeneration }
        guard stillStarting else { return false }
        // Without the microphone the call would start and send silence while showing "Listening".
        guard await microphoneAccess() else {
            if stillStarting {
                failClosed(
                    "Oppi needs microphone access for Live Voice. Turn it on in Settings.",
                    closeChannel: false
                )
            }
            return false
        }
        guard stillStarting else { return false }
        bind(connection, sessionId: sessionId)
        // A reply being read aloud would talk over the call, and a dictation take still running
        // (a call started from a Shortcut or the Action Button mid-take) would hold the mic.
        connection.audioPlayer.stop()
        await ComposerShared.stopDictationBeforeLiveVoice(manager: .shared)
        return stillStarting
    }

    func start(sessionId: String, routeScope: SessionRouteScope) async {
        guard !isEnding else { return }
        guard let channel else {
            failClosed("Live Voice is not connected to a server.", closeChannel: false)
            return
        }

        startGeneration &+= 1
        let generation = startGeneration
        // A start that replaces one still waiting lets that one return.
        let replaced = startWaiter
        startWaiter = nil
        replaced?.continuation.resume()
        consumeTask?.cancel()
        keepAliveTask?.cancel()
        keepAliveTask = nil
        audio?.stopPlayback()
        isSpeaking = false
        resetBargeIn()
        audio?.onPlaybackActiveChange = { [weak self] active in
            self?.isSpeaking = active
            self?.bargeInDetector.setPlaying(active)
        }
        audio?.onInterruption = { [weak self] began in
            self?.setOnHold(began)
        }
        audio?.onForeground = { [weak self] in
            self?.resumeHeldCallInForeground()
        }
        channel.onInboundAudio = { [weak self] data in
            guard let self, self.isLive, self.mayRunAudio, self.admitsReplyAudio() else { return }
            self.audio?.play(data)
        }
        channel.close()
        endsOrphanedCall = false
        pendingRequestId = nil
        didConfirmCall = false
        rejoinRequestId = nil
        startSent = false
        callState = nil
        lastError = nil
        statusText = "Connecting"
        connectedAt = nil
        isLive = true
        isStarting = false
        prepareIdentityForNewStart()

        let stream = channel.open(sessionId: sessionId, routeScope: routeScope)
        await withCheckedContinuation { continuation in
            startWaiter = StartWaiter(generation: generation, continuation: continuation)
            consume(stream, generation: generation)
        }
        guard generation == startGeneration else { return }
        // A failure while connecting has already failed the call closed (`lastError`); only a
        // stream that ended without one is left to fail here.
        if !didConfirmCall, lastError == nil {
            failClosed("Live Voice stream is unavailable.", closeChannel: true)
        }
    }

    /// Ends the call for good. Only End, the server, or a dead link end a call: leaving its
    /// chat does not. End also dismisses a failure the call surface is showing.
    func end() async {
        // End stops the mic and clears the call surface immediately, then sends the hang-up
        // before closing the call's socket (`isEnding` stays true until that teardown finishes,
        // so a new call or dictation cannot grab the mic mid-teardown). A start the server
        // never confirmed is still ended when its snapshot lands (`endsOrphanedCall`), and a
        // call it already ended or no longer has is over either way. So a failed call can
        // always be hung up, even when its reason was on screen.
        if let pendingEndTask {
            await pendingEndTask.value
            if !isStarting {
                lastError = nil
                if !isLive { statusText = Self.listening }
            }
            return
        }
        lastError = nil
        if !isLive { statusText = Self.listening }
        await finishCall()
    }

    /// Stops capture and clears the call surface now, then sends the hang-up and tears down
    /// the call's socket. `isEnding` stays true until that teardown finishes, so a new call or
    /// dictation cannot grab the microphone mid-teardown. With `failure`, the call ends on the
    /// server but stays on screen with that reason until the person presses End.
    private func finishActiveCall(_ callState: VoiceCallStateSnapshot, failure: String? = nil) async {
        let stage = didConfirmCall ? "in_call" : "starting"
        // Stop capture and clear the call surface now so the mic is off and the composer
        // frees at once. The reader stays until the end is out: cancelling it closes the
        // call's socket, which would cut the end off and leave the call running, detached,
        // on the server.
        isEnding = true
        isLive = false
        isStarting = false
        connectedAt = nil
        isMuted = false
        isOnHold = false
        lastError = failure
        statusText = failure ?? Self.listening
        channel?.onInboundAudio = nil
        stopCapture()
        memory.clearCallIdentity(forServer: serverKey)
        if failure == nil {
            // The new generation makes `handle` ignore the server's answer to the end.
            invalidateStartWaiter()
        }

        let generation = startGeneration
        let task = Task { @MainActor in
            defer { pendingEndTask = nil }
            await sendEnd(callState: callState)
            guard generation == startGeneration else { return }
            consumeTask?.cancel()
            resetLocalCall()
            if let failure {
                lastError = failure
                statusText = failure
                logFailure([
                    "reason": failure,
                    "stage": stage,
                    "call_id": callState.callId,
                ])
                resumeStartWaiter(generation: generation)
            }
        }
        pendingEndTask = task
        await task.value
    }

    private func finishCall() async {
        keepAliveTask?.cancel()
        keepAliveTask = nil

        if let callState, callState.lifecycle == .active {
            await finishActiveCall(callState)
            return
        }

        // Start was sent but the server has not confirmed a callId yet. The composer is free
        // at once, whatever the start does; this controller keeps waiting only to end the call
        // the start may still create (`endsOrphanedCall`, retired by the call center).
        if startSent || pendingRequestId != nil {
            endsOrphanedCall = true
            isLive = false
            isStarting = false
            connectedAt = nil
            lastError = nil
            statusText = Self.listening
            channel?.onInboundAudio = nil
            stopCapture()
            invalidateStartWaiter()
            return
        }

        invalidateStartWaiter()
        consumeTask?.cancel()
        resetLocalCall()
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        guard isMuted != muted else { return }
        isMuted = muted
        bargeInDetector.setMuted(muted)
        audio?.setMuted(muted)
    }

    // MARK: Audio interruptions

    /// The system took the call's audio session (`audio.onInterruption`): capture and playback
    /// stop without ending the call. Its return resumes them, reactivating the session; a
    /// resume iOS refuses fails the call with the reason.
    private func setOnHold(_ held: Bool) {
        guard isOnHold != held else { return }
        isOnHold = held
        updateAudioGate()
    }

    /// Back in the foreground with the call still on hold. iOS does not promise an
    /// interruption's end (an app suspended during a phone call may never get it), so the call
    /// resumes as the end would. A refusal means the interruption is still active (the phone
    /// call is still up): the call stays on hold for the end or the next return.
    private func resumeHeldCallInForeground() {
        guard isOnHold, isLive, callState?.lifecycle == .active, !captureStarted else { return }
        isOnHold = false
        Task { [weak self] in
            // An interruption may have begun again before this ran.
            guard let self, self.mayRunAudio, self.isLive, self.callState?.lifecycle == .active else { return }
            await self.startCaptureIfNeeded(refusalKeepsHold: true)
        }
    }

    /// Whether the call's audio may run now: not while the system holds it.
    private var mayRunAudio: Bool { !isOnHold }

    private func updateAudioGate() {
        guard mayRunAudio else {
            suspendCapture()
            return
        }
        guard isLive, callState?.lifecycle == .active, !captureStarted else { return }
        Task { [weak self] in
            // The gate may have closed again before this ran.
            guard let self, self.mayRunAudio, self.isLive, self.callState?.lifecycle == .active else { return }
            await self.startCaptureIfNeeded()
        }
    }

    func sendKeepAliveNow() async {
        guard let callState, callState.lifecycle == .active, rejoinRequestId == nil else { return }
        await send(
            .voiceCallKeepAlive(
                callId: callState.callId,
                controllerLeaseEpoch: callState.controllerLeaseEpoch,
                requestId: nextRequestId()
            )
        )
    }

    // nonisolated: the permission callback runs off the main actor (as in VoiceInputSystemAccess).
    nonisolated static func hasMicrophoneAccess() async -> Bool {
        if AVAudioApplication.shared.recordPermission == .undetermined {
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
        return AVAudioApplication.shared.recordPermission == .granted
    }

    private func bind(_ connection: ServerConnection, sessionId: String) {
        if bindsServerChannel {
            channel = ServerConnectionLiveVoiceChannel(connection: connection)
        }
        if audio == nil {
            audio = LiveVoiceAudioOwner(engine: LiveVoiceDuplexCaptureEngine(meter: meter))
        }
        let server = connection.credentials?.normalizedServerFingerprint
            ?? connection.credentials?.host
            ?? "default"
        // A remembered call belongs to the session it was started on.
        serverKey = "\(server).\(sessionId)"
    }

    private func consume(_ stream: AsyncStream<ServerMessage>, generation: UInt64) {
        consumeTask = Task { [weak self] in
            defer { self?.resumeStartWaiter(generation: generation) }
            for await message in stream {
                guard let self, !Task.isCancelled else { return }
                await self.handle(message, generation: generation)
            }
            // The stream finishes on its own only when the link is gone for good (device
            // revoked, auth refresh failed, session gone). Our own close paths cancel this
            // task, bump the generation, or clear isLive first. A pre-confirm finish is
            // start()'s to report (startWaiter is still set).
            guard let self, !Task.isCancelled, generation == self.startGeneration,
                  self.isLive, self.startWaiter == nil else { return }
            self.failClosed("Live Voice disconnected.", closeChannel: true)
        }
    }

    private func resumeStartWaiter(generation: UInt64) {
        guard let waiter = startWaiter, waiter.generation == generation else { return }
        startWaiter = nil
        waiter.continuation.resume()
    }

    private func handle(_ message: ServerMessage, generation: UInt64) async {
        if endsOrphanedCall {
            await handleOrphan(message)
            return
        }
        guard generation == startGeneration, !isEnding else { return }

        switch message {
        case .streamConnected:
            // A new socket: an attach sent on the old one will never be answered, nor will a
            // barge-in, and the old socket's reply audio cannot arrive on this one.
            rejoinRequestId = nil
            clearBargeInGate()
            await sendJoinOrStart()
        case .voiceCallState(let snapshot):
            apply(snapshot)
            if snapshot.lifecycle == .active {
                await startCaptureIfNeeded()
                if isLive {
                    confirmStart(generation: generation)
                }
            } else if snapshot.lifecycle == .ended {
                memory.clearCallIdentity(forServer: serverKey)
                failClosed(Self.endedText, closeChannel: true)
            }
        case .commandResult(let command, let requestId, let success, _, let error, _):
            // The session's stream also carries other callers' command results (model, compact).
            guard command.hasPrefix("voice_") else { return }
            if command == "voice_call_barge_in" {
                // After a success the server sends no more of the interrupted reply. After a
                // refusal (stale lease, the keepalive's to repair) it does,
                // so that reply stays dropped until its stream goes quiet.
                guard requestId != nil, requestId == bargeInRequestId else { return }
                bargeInRequestId = nil
                if !success { refusedReplyHeardAt = now() }
                return
            }
            if requestId != nil, requestId == rejoinRequestId {
                rejoinRequestId = nil
                if !success {
                    // The call is gone (ended, or the server no longer has it). The user is
                    // on this call: start a new one instead of failing it.
                    forgetStoredCall()
                    await sendStart()
                    return
                }
            }
            if !success, command == "voice_call_keepalive" {
                // The lease moved on under us (a server restart or a reconnect re-attached
                // the call): rejoin it instead of hanging up.
                await rejoinCall()
                return
            }
            if !success {
                failClosed(error ?? "Live Voice failed.", closeChannel: true)
                return
            }
            if !didConfirmCall, requestId != nil, requestId == pendingRequestId {
                confirmStart(generation: generation)
            }
        case .error(let message, _, let fatal):
            // The call rides the session's own stream, which also carries the session's run
            // errors. Once the call is up, a failed run is the agent's to say out loud, not a
            // reason to hang up; a fatal error (the session is gone) ends the call.
            if didConfirmCall, !fatal { return }
            failClosed(message, closeChannel: true)
        case .voiceDelegationUpdate(let update):
            // Status only. Playback stops when the user talks (a new partial transcript);
            // an update must not cut off speech already playing.
            if !update.text.isEmpty {
                statusText = update.text
            }
        default:
            break
        }
    }

    private func apply(_ snapshot: VoiceCallStateSnapshot) {
        let previousPartial = callState?.partialTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let nextPartial = snapshot.partialTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        callState = snapshot
        if !nextPartial.isEmpty, nextPartial != previousPartial {
            audio?.stopPlayback()
        }
        if snapshot.lifecycle == .ended {
            isLive = false
            connectedAt = nil
            statusText = "Listening"
            keepAliveTask?.cancel()
            keepAliveTask = nil
            memory.clearCallIdentity(forServer: serverKey)
            return
        }
        isLive = true
        persistIdentity(from: snapshot)
        statusText = Self.statusText(for: snapshot)
        if keepAliveTask == nil {
            startKeepAlive(generation: startGeneration)
        }
    }

    private static func statusText(for snapshot: VoiceCallStateSnapshot) -> String {
        if snapshot.frontend == .detached {
            return "Reconnecting"
        }
        // The user talking now outranks any older outcome; their words fill the field.
        let partial = snapshot.partialTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !partial.isEmpty {
            return "Listening"
        }
        // Only the newest request's failure is news; a later request supersedes an old one.
        if let latest = snapshot.delegations.last, latest.state == .blocked,
           let text = latest.latestText, !text.isEmpty {
            return text
        }
        return "Listening"
    }

    private func startKeepAlive(generation: UInt64) {
        keepAliveTask?.cancel()
        let interval = keepAliveInterval
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, generation == self.startGeneration, !Task.isCancelled else { return }
                await self.sendKeepAliveNow()
            }
        }
    }

    private func invalidateStartWaiter() {
        let waiter = startWaiter
        startWaiter = nil
        startGeneration &+= 1
        waiter?.continuation.resume()
    }

    private func prepareIdentityForNewStart() {
        if let identity = memory.callIdentity(forServer: serverKey) {
            clientCallId = identity.clientCallId
            return
        }
        if hasIssuedClientCallId {
            clientCallId = UUID().uuidString
        }
        hasIssuedClientCallId = true
    }

    private func sendJoinOrStart() async {
        if let callState, callState.lifecycle == .active {
            await rejoinCall()
            return
        }
        if let identity = memory.callIdentity(forServer: serverKey) {
            clientCallId = identity.clientCallId
            await sendAttach(callId: identity.callId, lastEventSeq: identity.eventSeq)
            rejoinRequestId = pendingRequestId
            return
        }
        // A reconnect with the start already sent: its reply went down with the old socket.
        // The same clientCallId makes the resend idempotent on the server (it re-enters the
        // call the first start created, or creates it); a rejected resend fails the call.
        await sendStart()
    }

    private func rejoinCall() async {
        guard let callState, callState.lifecycle == .active, rejoinRequestId == nil else { return }
        await sendAttach(callId: callState.callId, lastEventSeq: callState.eventSeq)
        rejoinRequestId = pendingRequestId
    }

    private func forgetStoredCall() {
        memory.clearCallIdentity(forServer: serverKey)
        clientCallId = UUID().uuidString
    }

    private func sendStart() async {
        let requestId = nextRequestId()
        pendingRequestId = requestId
        startSent = true
        await send(.voiceCallStart(clientCallId: clientCallId, requestId: requestId))
    }

    private func sendAttach(callId: String, lastEventSeq: Int?) async {
        let requestId = nextRequestId()
        pendingRequestId = requestId
        await send(
            .voiceCallAttach(
                callId: callId,
                lastEventSeq: lastEventSeq,
                requestId: requestId
            )
        )
    }

    private func sendEnd(callState: VoiceCallStateSnapshot) async {
        let requestId = nextRequestId()
        pendingRequestId = requestId
        await send(
            .voiceCallEnd(
                callId: callState.callId,
                controllerLeaseEpoch: callState.controllerLeaseEpoch,
                requestId: requestId
            )
        )
    }

    private func handleOrphan(_ message: ServerMessage) async {
        switch message {
        case .streamConnected:
            // The socket dropped after the start (or attach) went out, so its snapshot will
            // never come. Ask again: the same clientCallId re-enters the call the first start
            // made, and the snapshot reaches the end this orphan is waiting to send.
            if startSent {
                await sendStart()
            } else if let identity = memory.callIdentity(forServer: serverKey) {
                await sendAttach(callId: identity.callId, lastEventSeq: identity.eventSeq)
            }
        case .voiceCallState(let snapshot):
            guard snapshot.lifecycle == .active else { return }
            await sendEnd(callState: snapshot)
            guard !Task.isCancelled, endsOrphanedCall else { return }
            resetLocalCall()
        case .commandResult(_, let requestId, let success, _, _, _):
            // The stream also carries other callers' results; only the orphan's own request
            // failing means there is no call to finish. The person already pressed End, so it
            // closes quietly with no error left on the composer.
            if !success, requestId != nil, requestId == pendingRequestId {
                resetLocalCall()
            }
        case .error(_, _, let fatal):
            // A run error on the session's stream is not about this call; a fatal one means the
            // session is gone, so the call cannot be finished.
            if fatal {
                resetLocalCall()
            }
        default:
            break
        }
    }

    private func confirmStart(generation: UInt64) {
        didConfirmCall = true
        if connectedAt == nil {
            connectedAt = Date()
        }
        // Every call state (each partial transcript while the user talks) confirms the call.
        // Restarting the timer here would starve the keepalive during long speech and let
        // the server's lease expire under a live call.
        if keepAliveTask == nil {
            startKeepAlive(generation: generation)
        }
        resumeStartWaiter(generation: generation)
    }

    private func persistIdentity(from snapshot: VoiceCallStateSnapshot) {
        memory.store(
            callIdentity: LiveVoiceCallIdentity(
                callId: snapshot.callId,
                clientCallId: clientCallId,
                eventSeq: snapshot.eventSeq
            ),
            forServer: serverKey
        )
    }

    private func startCaptureIfNeeded(refusalKeepsHold: Bool = false) async {
        guard let audio, !captureStarted, mayRunAudio else { return }
        let generation = startGeneration
        captureStarted = true
        audio.onPCM = { [weak self] data in
            self?.listenForBargeIn(data)
            Task { await self?.forwardAudio(data) }
        }
        do {
            try await audio.start()
            // A start (or a resume after hold) opens the mic; a muted call stays muted.
            if isMuted { audio.setMuted(true) }
        } catch {
            guard generation == startGeneration else { return }
            if refusalKeepsHold {
                ClientLog.info("LiveVoice", "Resume refused; call stays on hold", metadata: [
                    "error_domain": (error as NSError).domain,
                    "error_code": String((error as NSError).code),
                ])
                isOnHold = true
                suspendCapture()
                return
            }
            keepAliveTask?.cancel()
            keepAliveTask = nil
            let message = error.localizedDescription
            if let activeCall = callState, activeCall.lifecycle == .active {
                await finishActiveCall(activeCall, failure: message)
                return
            }
            channel?.onInboundAudio = nil
            memory.clearCallIdentity(forServer: serverKey)
            failClosed(message, closeChannel: true)
        }
    }

    /// Stops the reply the moment the caller talks over it, then tells the server to drop the
    /// rest. One barge-in per reply; the detector re-arms when the next reply starts.
    private func listenForBargeIn(_ pcm: Data) {
        // Most mic buffers arrive with no reply playing; they cost nothing here.
        guard isSpeaking, isLive, mayRunAudio, bargeInRequestId == nil,
              let callState, callState.lifecycle == .active else { return }
        let playbackDBFS = meter.current.playbackDBFS
        guard let micDBFS = bargeInDetector.observe(pcm16: pcm, playbackDBFS: playbackDBFS) else { return }
        let requestId = nextRequestId()
        bargeInRequestId = requestId
        audio?.stopPlayback()
        ClientLog.info("LiveVoice", "Barge-in", metadata: [
            "mic_dbfs": String(Int(micDBFS.rounded())),
            "playback_dbfs": String(Int(playbackDBFS.rounded())),
            "buffer_ms": String(Int((LiveVoiceBargeInDetector.duration(pcm16: pcm) * 1_000).rounded())),
        ])
        Task {
            await send(.voiceCallBargeIn(
                callId: callState.callId,
                controllerLeaseEpoch: callState.controllerLeaseEpoch,
                requestId: requestId
            ))
        }
    }

    /// Whether inbound call audio may play: not while a barge-in waits for its result, nor while
    /// a refused one's reply is still streaming.
    private func admitsReplyAudio() -> Bool {
        guard bargeInRequestId == nil else { return false }
        guard let heardAt = refusedReplyHeardAt else { return true }
        let current = now()
        if current - heardAt >= LiveVoicePlaybackScheduler.replyGap {
            refusedReplyHeardAt = nil
            return true
        }
        refusedReplyHeardAt = current
        return false
    }

    private func clearBargeInGate() {
        bargeInRequestId = nil
        refusedReplyHeardAt = nil
    }

    /// A fresh detector for a new call; the gate opens.
    private func resetBargeIn() {
        bargeInDetector = LiveVoiceBargeInDetector()
        bargeInDetector.setMuted(isMuted)
        clearBargeInGate()
    }

    private func logBargeInSummary() {
        let stats = bargeInDetector.stats
        guard stats.peakMicDBFS > LiveVoiceBargeInDetector.silenceDBFS else { return }
        ClientLog.info("LiveVoice", "Barge-in summary", metadata: [
            "fires": String(stats.fires),
            "peak_mic_dbfs": String(Int(stats.peakMicDBFS.rounded())),
        ])
    }

    private func forwardAudio(_ pcm: Data) async {
        guard isLive, !isMuted, !pcm.isEmpty else { return }
        try? await channel?.sendAudio(pcm)
    }

    /// Hold, or the system took the audio session: stop the audio, keep the call.
    private func suspendCapture() {
        guard captureStarted else { return }
        captureStarted = false
        audio?.onPCM = nil
        audio?.suspend()
        isSpeaking = false
        // Playback is gone with the audio; the next reply re-arms the detector. Its stats
        // carry on to the call's summary.
        bargeInDetector.setPlaying(false)
        clearBargeInGate()
    }

    private func stopCapture() {
        captureStarted = false
        audio?.onPCM = nil
        audio?.stopPlayback()
        audio?.stop()
        isSpeaking = false
        logBargeInSummary()
        resetBargeIn()
    }

    private func failClosed(_ message: String, closeChannel: Bool) {
        // The reason is the text the composer shows, which a one-line composer may cut short.
        var failure = ["reason": message, "stage": didConfirmCall ? "in_call" : "starting"]
        if let callId = callState?.callId { failure["call_id"] = callId }
        logFailure(failure)
        lastError = message
        isLive = false
        isStarting = false
        isEnding = false
        connectedAt = nil
        isMuted = false
        isOnHold = false
        statusText = message
        stopCapture()
        keepAliveTask?.cancel()
        keepAliveTask = nil
        didConfirmCall = false
        startSent = false
        pendingRequestId = nil
        endsOrphanedCall = false
        rejoinRequestId = nil
        callState = nil
        if closeChannel {
            consumeTask?.cancel()
            channel?.close()
        }
        resumeStartWaiter(generation: startGeneration)
    }

    private func resetLocalCall() {
        memory.clearCallIdentity(forServer: serverKey)
        channel?.close()
        didConfirmCall = false
        startSent = false
        pendingRequestId = nil
        endsOrphanedCall = false
        rejoinRequestId = nil
        callState = nil
        lastError = nil
        statusText = Self.listening
        isLive = false
        isStarting = false
        isEnding = false
        connectedAt = nil
        isMuted = false
        isOnHold = false
        stopCapture()
    }

    private func send(_ message: ClientMessage) async {
        try? await channel?.send(message)
    }

    private func nextRequestId() -> String {
        UUID().uuidString
    }
}

/// The call's own stream to its session, from `ServerConnection.makeLiveVoiceWebSocketClient`.
/// The connection keeps no reference to it, so focusing another session, switching the active
/// server, or a chat releasing its stream leaves the call's socket alone.
@MainActor
final class ServerConnectionLiveVoiceChannel: LiveVoiceCallChannel {
    private let connection: ServerConnection
    private var client: WebSocketClient?
    /// The call's start, to send again after a yes the server asked for.
    private var startMessage: ClientMessage?
    private var consumeTask: Task<Void, Never>?
    var onInboundAudio: (@MainActor (Data) -> Void)?

    init(connection: ServerConnection) {
        self.connection = connection
    }

    func open(sessionId: String, routeScope: SessionRouteScope) -> AsyncStream<ServerMessage> {
        close()
        guard let client = connection.makeLiveVoiceWebSocketClient(
            sessionId: sessionId,
            routeScope: routeScope
        ) else {
            return AsyncStream { $0.finish() }
        }
        self.client = client
        client.onBinaryFrame = { [weak self] data in
            self?.onInboundAudio?(data)
        }
        let frames = client.connect()
        return AsyncStream { continuation in
            let task = Task { [weak self] in
                var allowed: AISharingRequired?
                for await frame in frames {
                    guard case .sharingRequired(let command, let requestId, let required) = frame.message else {
                        continuation.yield(frame.message)
                        continue
                    }
                    if let start = self?.startMessage, let gate = client.aiSharing,
                       await gate.allows(required, after: allowed) {
                        allowed = required
                        if (try? await client.send(start)) != nil { continue }
                    }
                    continuation.yield(.commandResult(
                        command: command, requestId: requestId, success: false, data: nil,
                        error: AISharingRequiredError(required: required).localizedDescription
                    ))
                }
                continuation.finish()
            }
            consumeTask = task
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    func send(_ message: ClientMessage) async throws {
        if case .voiceCallStart = message { startMessage = message }
        try await client?.send(message)
    }

    func sendAudio(_ pcm: Data) async throws {
        try await client?.sendBinary(pcm)
    }

    func close() {
        consumeTask?.cancel()
        consumeTask = nil
        client?.disconnect()
        client = nil
    }
}

@MainActor
final class UserDefaultsLiveVoiceSessionMemory: LiveVoiceSessionMemory {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func callIdentity(forServer serverKey: String) -> LiveVoiceCallIdentity? {
        let prefix = callKeyPrefix(for: serverKey)
        guard let callId = defaults.string(forKey: prefix + ".callId")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !callId.isEmpty,
              let clientCallId = defaults.string(forKey: prefix + ".clientCallId")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clientCallId.isEmpty else {
            return nil
        }
        return LiveVoiceCallIdentity(
            callId: callId,
            clientCallId: clientCallId,
            eventSeq: defaults.integer(forKey: prefix + ".eventSeq")
        )
    }

    func store(callIdentity: LiveVoiceCallIdentity, forServer serverKey: String) {
        let prefix = callKeyPrefix(for: serverKey)
        defaults.set(callIdentity.callId, forKey: prefix + ".callId")
        defaults.set(callIdentity.clientCallId, forKey: prefix + ".clientCallId")
        defaults.set(callIdentity.eventSeq, forKey: prefix + ".eventSeq")
    }

    func clearCallIdentity(forServer serverKey: String) {
        let prefix = callKeyPrefix(for: serverKey)
        defaults.removeObject(forKey: prefix + ".callId")
        defaults.removeObject(forKey: prefix + ".clientCallId")
        defaults.removeObject(forKey: prefix + ".eventSeq")
    }

    private func callKeyPrefix(for serverKey: String) -> String {
        "oppi.liveVoice.call.\(serverKey)"
    }
}
