import AVFoundation
import CoreMedia
import Foundation
import MediaPlayer
import os.log

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "AudioPlayer")

/// Manages audio playback for chat-rendered media.
///
/// Supports:
/// - playback of local audio files
/// - playback of inlined base64 audio blobs from tool output
///
/// Tracks which item is currently playing so the UI can render
/// per-row play/stop/loading state.
@MainActor @Observable
final class AudioPlayerService: NSObject, VoicePlaybackCaptureCoordinating {
    nonisolated static let stateDidChangeNotification = Notification.Name("AudioPlayerService.stateDidChange")
    nonisolated static let previousPlayingItemIDUserInfoKey = "previousPlayingItemID"
    nonisolated static let playingItemIDUserInfoKey = "playingItemID"
    nonisolated static let previousLoadingItemIDUserInfoKey = "previousLoadingItemID"
    nonisolated static let loadingItemIDUserInfoKey = "loadingItemID"

    private(set) static weak var activePlaybackOwner: AudioPlayerService?
    // ServerConnection owns each player, but AVAudioSession is process-wide.
    // Weak, identity-scoped claims cover every player (including newly created
    // ones) without retaining departed servers or letting unrelated release
    // calls remove another capture owner's protection.
    private struct CaptureInterruptionOwner {
        weak var owner: AnyObject?
    }
    private static var captureInterruptionOwners: [ObjectIdentifier: CaptureInterruptionOwner] = [:]
    private static var hasCaptureInterruption: Bool {
        // Keep weak boxes in Swift: NSHashTable.allObjects would retain its
        // snapshot's players until an unrelated autorelease-pool drain.
        captureInterruptionOwners = captureInterruptionOwners.filter { $0.value.owner != nil }
        return !captureInterruptionOwners.isEmpty
    }
    struct SessionContext: Equatable {
        let sessionID: String
        let sessionTitle: String
        let modelID: String?

        var provider: String? {
            Self.provider(from: modelID)
        }

        var modelTitle: String? {
            Self.shortModelName(from: modelID)
        }

        private static func provider(from modelID: String?) -> String? {
            guard let modelID,
                  let slashIndex = modelID.firstIndex(of: "/") else {
                return nil
            }
            let provider = String(modelID[..<slashIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            return provider.isEmpty ? nil : provider
        }

        private static func shortModelName(from modelID: String?) -> String? {
            guard let modelID else { return nil }
            let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let name = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
            return name.replacingOccurrences(of: "claude-", with: "")
        }
    }

    struct NowPlayingPresentation: Equatable {
        let sessionID: String
        let title: String
        let subtitle: String
        let provider: String?
    }

    /// Where a voice message's WAV lives. Every surface hands it over as it got it.
    enum VoiceClipSource {
        /// Inline in the tool result. Local: it plays through `AVAudioPlayer` with no loading state.
        case base64(String)
        /// A stored session attachment, streamed once `resolve` gives its authenticated source.
        case attachment(
            id: String,
            resolve: (_ attachmentId: String, _ mimeType: String?, _ sourceFileExtension: String?) async throws
                -> AuthenticatedMediaSource
        )
    }

    nonisolated private static let nowPlayingFallbackTitle = "Voice reply"
    nonisolated private static let nowPlayingFallbackArtist = "Oppi"

    /// ID of the ChatItem currently playing (nil when idle).
    private(set) var playingItemID: String?

    /// ID of the ChatItem currently loading/decoding audio.
    private(set) var loadingItemID: String?

    struct PlaybackFailure: Equatable {
        let itemID: String
        let reason: String
    }

    /// The item whose last start or load failed, so its controls can say why
    /// instead of silently returning to Play. Cleared by the next attempt or stop.
    private(set) var playbackFailure: PlaybackFailure?

    /// Elapsed playback time for the active item.
    private(set) var currentTime: TimeInterval = 0

    /// Known duration for the active item. Nil for live streams.
    private(set) var duration: TimeInterval?

    /// True when the active item is paused rather than stopped, whether the
    /// listener paused it or the system did (a call, Siri, headphones out).
    private(set) var isPaused = false

    /// Set when the system, not the listener, paused the active item. Only an item
    /// paused for an interruption resumes when that interruption ends.
    private enum SystemPause: Equatable {
        /// AVPlayer paused itself; `since` is `ProcessInfo.systemUptime`.
        case player(since: TimeInterval)
        case interruption
    }
    private var systemPause: SystemPause?

    /// Listening speed for file, clip, and media playback. Live PCM streams play at 1×.
    private(set) var playbackRate: Float = AudioPlaybackRate.stored()

    /// Chapters from the active file's own metadata (M4B/MP4). Empty when it has none.
    private(set) var chapters: [AudioChapter] = []

    private(set) var sleepTimer: AudioSleepTimer?

    var resumeStore = AudioResumeStore()
    /// File path or media URL of the active long recording, for resume; a data
    /// source's track adds the version it was served as (`AuthenticatedMediaSource.resumeKey`).
    private var resumeKey: String?
    private var lastResumeSaveAt: Date?
    private var chapterLoadTask: Task<Void, Never>?
    /// AVPlayer seeks land asynchronously and its clock reads the old position until
    /// then. While set, `currentTime` stays on this target so resume saves and the
    /// sleep timer never see the stale clock.
    private var pendingMediaSeekTarget: TimeInterval?
    /// Identifies the latest media seek; an older or cancelled seek never clears the hold.
    private var mediaSeekToken = 0
    /// A resumed stream waits for its first seek to land before playing, so it never
    /// plays or saves from the beginning. Whichever seek lands last starts it.
    private var mediaStartAwaitingSeek = false

    private var nowPlayingItemTitle: String?
    /// The playing file's tags and cover, for the lock screen; nil for voice replies.
    private(set) var nowPlayingTrack: NowPlayingTrack?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var nowPlayingArtworkTask: Task<Void, Never>?
    /// Timed sidecar owned by the active file so compact and full-screen players
    /// follow the same subtitle track.
    private(set) var nowPlayingTimedText: TimedText.LoadResult = .empty
    private(set) var isNowPlayingTimedTextLoading = false
    private var timedTextLoadTask: Task<Void, Never>?

    var hasActivePlayback: Bool {
        playingItemID != nil || loadingItemID != nil || streamID != nil
    }

    var isPlaybackActiveForCapture: Bool {
        if player?.isPlaying == true { return true }
        if let mediaPlayer = mediaPlaybackSession?.player,
           Self.isMediaPlaybackActive(
               rate: mediaPlayer.rate,
               timeControlStatus: mediaPlayer.timeControlStatus
           ) {
            return true
        }
        return streamID != nil && !isPaused && streamNode?.isPlaying == true
    }

    nonisolated static func isMediaPlaybackActive(
        rate: Float,
        timeControlStatus: AVPlayer.TimeControlStatus
    ) -> Bool {
        rate != 0 || timeControlStatus == .playing || timeControlStatus == .waitingToPlayAtSpecifiedRate
    }

    /// Session whose current PCM stream still depends on live focused-session delivery.
    /// Buffered/local playback stays active after this becomes nil.
    var activeLiveTransportSessionID: String? {
        guard streamID != nil, !streamReceivedDone else { return nil }
        return streamSessionID ?? activePlaybackContext?.sessionID
    }

    var hasActiveLiveTransportPlayback: Bool {
        activeLiveTransportSessionID != nil
    }

    /// Inline voice clips and local files. They stay off the AVPlayer path on
    /// purpose: AVAudioPlayer plays at once, while AVPlayer needed 10-60 ms to
    /// ready a local WAV in the simulator, which the controls would show as loading.
    private var player: AVAudioPlayer?
    private var mediaPlaybackSession: AuthenticatedMediaPlaybackSession?
    private var mediaStatusObservation: NSKeyValueObservation?
    private var mediaTimeControlObservation: NSKeyValueObservation?
    private var mediaEndObserver: NSObjectProtocol?
    private var sessionContext: SessionContext?
    private var activePlaybackContext: SessionContext?
    private var lastNowPlayingDurationSeconds: Double?
    private var lastNowPlayingIsLiveStream = false
    private var playbackDelegate: PlaybackDelegate?
    private var streamEngine: AVAudioEngine?
    private var streamNode: AVAudioPlayerNode?
    private var streamFormat: AVAudioFormat?
    private var streamID: String?
    private var streamSessionID: String?
    /// Reads a message aloud: fetches server-synthesized PCM and feeds the stream graph.
    private var speechTask: Task<Void, Never>?
    /// A voice message decoding its inline audio or resolving its attachment before it plays.
    private var voiceClipTask: Task<Void, Never>?
    private var suppressedAudioStreamIDs: Set<String> = []
    private var playbackSuppressedForCapture: Bool {
        Self.hasCaptureInterruption
    }
    private struct PendingStreamBuffer {
        let token: UUID
        let buffer: AVAudioPCMBuffer
    }
    private var streamPendingBuffers: [PendingStreamBuffer] = []
    private var streamEngineGeneration = 0
    private var streamConfigurationObserver: NSObjectProtocol?
    private var streamRebuildScheduled = false
    private var streamConfigurationChangePending = false
    private var streamGenerationInvalidated = false
    private var streamCompletionsDuringConfigurationChange: Set<UUID> = []
    private var streamReceivedDone = false
    private var progressTimer: Timer?
    private var mediaTimeObserver: Any?

    override init() {
        super.init()
    }

    var nowPlayingPresentation: NowPlayingPresentation? {
        guard hasActivePlayback else { return nil }
        let context = activePlaybackContext ?? sessionContext
        let title = nowPlayingTrack?.title ?? nowPlayingItemTitle ?? Self.nowPlayingFallbackTitle
        // A file is credited to its artist, not to the model of the chat it is in.
        let subtitle = nowPlayingTrack.map { $0.artist ?? Self.nowPlayingFallbackArtist }
            ?? context?.modelTitle
            ?? "Session \((context?.sessionID.prefix(8)).map(String.init) ?? "")"
        return NowPlayingPresentation(
            sessionID: context?.sessionID ?? "",
            title: title,
            subtitle: subtitle.isEmpty ? Self.nowPlayingFallbackArtist : subtitle,
            provider: context?.provider
        )
    }

    /// Last path component of the playing file, media URL/path, or markdown embed.
    /// Session display titles are never used. Empty names fall back to "Voice reply".
    nonisolated static func nowPlayingDisplayTitle(
        fileURL: URL? = nil,
        mediaURL: URL? = nil,
        embedName: String? = nil
    ) -> String {
        if let embedName, let name = fileName(fromPath: embedName) {
            return name
        }
        if let fileURL, let name = fileName(fromPath: fileURL.lastPathComponent) {
            return name
        }
        if let mediaURL, let name = fileName(fromMediaURL: mediaURL) {
            return name
        }
        return nowPlayingFallbackTitle
    }

    func setSessionContext(_ session: Session?) {
        let updatedContext = session.map {
            SessionContext(
                sessionID: $0.id,
                sessionTitle: $0.displayTitle,
                modelID: $0.model
            )
        }
        sessionContext = updatedContext
        if let updatedContext,
           activePlaybackContext?.sessionID == updatedContext.sessionID {
            activePlaybackContext = updatedContext
        }
        guard hasActivePlayback else { return }
        updateNowPlayingInfo(
            durationSeconds: lastNowPlayingDurationSeconds,
            isLiveStream: lastNowPlayingIsLiveStream
        )
    }

    /// Play a pre-generated local audio clip file.
    func toggleFilePlayback(fileURL: URL, itemID: String, mode: String = "manual") {
        if playingItemID == itemID || loadingItemID == itemID {
            stop()
            return
        }

        let startedAtMs = ChatSessionTelemetry.nowMs()
        stop()
        do {
            try play(fileURL: fileURL, itemID: itemID, mode: mode, startedAtMs: startedAtMs)
        } catch {
            reportPlaybackFailure(itemID: itemID, source: "file", phase: .start, error: error)
        }
    }

    /// Play an in-memory base64-decoded audio blob.
    func toggleDataPlayback(data: Data, itemID: String, mode: String = "manual") {
        if playingItemID == itemID || loadingItemID == itemID {
            stop()
            return
        }

        let startedAtMs = ChatSessionTelemetry.nowMs()
        stop()
        do {
            try play(data: data, itemID: itemID, mode: mode, startedAtMs: startedAtMs)
        } catch {
            reportPlaybackFailure(itemID: itemID, source: "data", phase: .start, error: error)
        }
    }

    /// Starts a voice message from its source, or stops it when it is already
    /// loading or playing. Whatever played before stops at once.
    ///
    /// Inline audio decodes off the main actor and then plays with no loading
    /// state in between. An attachment shows as loading while it resolves, so a
    /// second toggle or any `stop()` cancels it. `onUnavailable` runs when the
    /// audio cannot be decoded or resolved; a failed start sets `playbackFailure`
    /// as for every other source. Voice replies autoplay through `handleAudioStream`,
    /// so this is always a listener's tap.
    func toggleVoiceClip(
        _ clip: VoiceClipSource,
        itemID: String,
        onUnavailable: @escaping @MainActor () -> Void = {}
    ) {
        let isThisClip = playingItemID == itemID || loadingItemID == itemID
        stop()
        guard !isThisClip else { return }
        switch clip {
        case .base64(let base64):
            voiceClipTask = Task { [weak self] in
                // The payload can be megabytes: decode off the main thread. Unknown
                // characters (whitespace, line breaks) are skipped, not stripped first.
                let data = await Task.detached(priority: .userInitiated) {
                    Data(base64Encoded: base64, options: .ignoreUnknownCharacters)
                }.value
                guard !Task.isCancelled, let self else { return }
                guard let data else {
                    onUnavailable()
                    return
                }
                self.toggleDataPlayback(data: data, itemID: itemID)
            }
        case .attachment(let attachmentId, let resolve):
            guard !playbackSuppressedForCapture else { return }
            claimGlobalPlaybackOwnership()
            activePlaybackContext = sessionContext
            setPlaybackState(playing: nil, loading: itemID)
            voiceClipTask = Task { [weak self] in
                let source: AuthenticatedMediaSource
                do {
                    source = try await resolve(attachmentId, "audio/wav", "wav")
                } catch {
                    guard !Task.isCancelled, let self, self.loadingItemID == itemID else { return }
                    self.stop()
                    onUnavailable()
                    return
                }
                guard !Task.isCancelled, let self, self.loadingItemID == itemID else { return }
                self.playResolvedVoiceClip(source: source, itemID: itemID)
            }
        }
    }

    private func playResolvedVoiceClip(source: AuthenticatedMediaSource, itemID: String) {
        // A capture (dictation, a Live Voice call) took the session while the
        // attachment resolved. Switching it to playback would cut that capture off.
        guard !playbackSuppressedForCapture else {
            stop()
            return
        }
        do {
            // Timed from here, as for every media start: resolving is not playback latency.
            try play(
                source: source,
                itemID: itemID,
                mode: "manual",
                track: nil,
                timedText: .empty,
                timedTextLoader: nil,
                startedAtMs: ChatSessionTelemetry.nowMs()
            )
        } catch {
            stop()
            reportPlaybackFailure(itemID: itemID, source: "media", phase: .start, error: error)
        }
    }

    /// Stream a bearer-authenticated media attachment through AVFoundation.
    /// `track` names the file on the lock screen; without one it is the file name.
    func toggleMediaPlayback(
        source: AuthenticatedMediaSource,
        itemID: String,
        mode: String = "manual",
        track: NowPlayingTrack? = nil,
        timedText: TimedText.LoadResult = .empty,
        timedTextLoader: (() async -> TimedText.LoadResult)? = nil
    ) {
        if playingItemID == itemID || loadingItemID == itemID {
            stop()
            return
        }

        let startedAtMs = ChatSessionTelemetry.nowMs()
        stop()
        do {
            try play(
                source: source,
                itemID: itemID,
                mode: mode,
                track: track,
                timedText: timedText,
                timedTextLoader: timedTextLoader,
                startedAtMs: startedAtMs
            )
        } catch {
            reportPlaybackFailure(itemID: itemID, source: "media", phase: .start, error: error)
        }
    }

    static var isProcessPlaybackActiveForCapture: Bool {
        activePlaybackOwner?.isPlaybackActiveForCapture == true
    }

    static func beginProcessCaptureInterruption(owner: AnyObject) {
        // Keep existing playback on the mixed capture session; suppress only
        // new autoplay, and keep every retained player's resume capture-safe.
        _ = hasCaptureInterruption // prune departed owners before adding a claim
        captureInterruptionOwners[ObjectIdentifier(owner)] = CaptureInterruptionOwner(owner: owner)
    }

    @discardableResult
    static func endProcessCaptureInterruption(owner: AnyObject) -> Bool {
        let id = ObjectIdentifier(owner)
        guard captureInterruptionOwners[id]?.owner === owner else { return false }
        captureInterruptionOwners[id] = nil
        // A different capture still owns routing. Do not restore or deactivate.
        guard !hasCaptureInterruption else { return true }
        return activePlaybackOwner?.restorePlaybackSessionAfterCapture() ?? false
    }

    func beginCaptureInterruption() {
        Self.beginProcessCaptureInterruption(owner: self)
    }

    func endCaptureInterruption() {
        Self.endProcessCaptureInterruption(owner: self)
    }

    private func restorePlaybackSessionAfterCapture() -> Bool {
        guard isPlaybackActiveForCapture else { return false }
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playback, mode: .default)
            try audioSession.setActive(true)
            return true
        } catch {
            ClientLog.warning("AudioPlayer", "Could not restore playback session after dictation", metadata: [
                "error_domain": (error as NSError).domain,
                "error_code": String((error as NSError).code),
            ])
            return false
        }
    }

    func stop() {
        playbackFailure = nil
        speechTask?.cancel()
        speechTask = nil
        voiceClipTask?.cancel()
        voiceClipTask = nil
        let activeStreamID = streamID
        saveResumePosition()
        endLongformItem()
        player?.stop()
        player = nil
        playbackDelegate = nil
        stopProgressUpdates()
        currentTime = 0
        duration = nil
        isPaused = false
        systemPause = nil
        nowPlayingItemTitle = nil
        nowPlayingTimedText = .empty
        isNowPlayingTimedTextLoading = false
        timedTextLoadTask?.cancel()
        timedTextLoadTask = nil
        stopMediaPlaybackSession()
        stopAudioStream(clearState: false)
        if let activeStreamID {
            suppressedAudioStreamIDs.insert(activeStreamID)
        }
        deactivatePlaybackAudioSessionIfPossible()
        setPlaybackState(playing: nil, loading: nil)
        clearGlobalPlaybackOwnershipIfNeeded()
    }

    func pause() {
        systemPause = nil
        pausePlayback()
    }

    private func pausePlayback() {
        guard playingItemID != nil, !isPaused else { return }
        player?.pause()
        mediaPlaybackSession?.player.pause()
        streamNode?.pause()
        isPaused = true
        sleepTimer?.pause(now: Date())
        saveResumePosition()
        stopProgressUpdates()
        publishProgress()
        updateNowPlayingInfo(
            durationSeconds: duration ?? lastNowPlayingDurationSeconds,
            isLiveStream: lastNowPlayingIsLiveStream,
            playbackRate: 0
        )
    }

    func resume() {
        guard playingItemID != nil, isPaused else { return }
        systemPause = nil
        // A paused item does not reclaim playback when dictation releases its
        // session. Category/options survive deactivation, so explicit resume
        // must restore them before either a retained player or PCM graph runs.
        // While capture owns the session, leave its mixed routing untouched.
        if !playbackSuppressedForCapture {
            do {
                let audioSession = AVAudioSession.sharedInstance()
                try audioSession.setCategory(.playback, mode: .default)
                try audioSession.setActive(true)
            } catch {
                recordVoicePlaybackError(source: "resume", phase: .activate, error: error)
                ClientLog.warning("AudioPlayer", "Could not activate playback session on resume", metadata: [
                    "error_domain": (error as NSError).domain,
                    "error_code": String((error as NSError).code),
                ])
                return
            }
        }
        player?.play()
        mediaPlaybackSession?.player.play()
        // An explicit resume starts the stream itself; a landing seek must not start it again.
        mediaStartAwaitingSeek = false
        isPaused = false
        sleepTimer?.resume(now: Date())
        if streamNode != nil, ensureStreamEngineIsRunning() {
            streamNode?.play()
        }
        startProgressUpdates()
        publishProgress()
        updateNowPlayingInfo(
            durationSeconds: duration ?? lastNowPlayingDurationSeconds,
            isLiveStream: lastNowPlayingIsLiveStream
        )
    }

    /// Control Center and the full-screen player both skip by this interval.
    static let skipInterval: TimeInterval = 15

    func skip(by interval: TimeInterval) {
        guard playingItemID != nil else { return }
        guard let target = Self.skipTarget(
            currentTime: currentTime,
            duration: duration,
            interval: interval
        ) else { return }
        seek(to: target)
    }

    /// Durationless streams cannot seek, so both skip directions are no-ops.
    nonisolated private static func skipTarget(
        currentTime: TimeInterval,
        duration: TimeInterval?,
        interval: TimeInterval
    ) -> TimeInterval? {
        guard currentTime.isFinite, interval.isFinite, interval != 0 else { return nil }
        guard let knownDuration = duration,
              knownDuration.isFinite,
              knownDuration >= 0 else {
            return nil
        }
        return min(knownDuration, max(0, currentTime + interval))
    }

    func seek(to time: TimeInterval) {
        guard playingItemID != nil, time.isFinite, time >= 0 else { return }
        if let player {
            player.currentTime = min(time, player.duration)
        }
        if let mediaPlayer = mediaPlaybackSession?.player {
            let duration = mediaPlayer.currentItem?.duration.seconds
            let clamped = duration?.isFinite == true ? min(time, duration ?? time) : time
            seekMedia(mediaPlayer, to: clamped)
        }
        currentTime = time
        sleepTimer?.seek(to: time, chapters: chapters, duration: duration)
        saveResumePosition()
        publishProgress()
        // Pass the seek target, not currentTime: publishProgress can read a stale AVPlayer clock.
        updateNowPlayingInfo(
            durationSeconds: duration ?? lastNowPlayingDurationSeconds,
            isLiveStream: lastNowPlayingIsLiveStream,
            elapsed: time
        )
    }

    // MARK: - Long-form listening

    func setPlaybackRate(_ rate: Float) {
        // Live voice streams play at normal speed; a change made during one must not rewrite the saved speed.
        guard streamID == nil, AudioPlaybackRate.options.contains(rate) else { return }
        playbackRate = rate
        AudioPlaybackRate.store(rate)
        player?.rate = rate
        if let mediaPlayer = mediaPlaybackSession?.player {
            mediaPlayer.defaultRate = rate
            if !isPaused, mediaPlayer.rate != 0 { mediaPlayer.rate = rate }
        }
        updateNowPlayingInfo(
            durationSeconds: duration ?? lastNowPlayingDurationSeconds,
            isLiveStream: lastNowPlayingIsLiveStream
        )
        publishProgress()
    }

    func setSleepTimer(_ option: AudioSleepTimer.Option?) {
        sleepTimer = option.map {
            AudioSleepTimer(
                $0,
                now: Date(),
                isPlaying: playingItemID != nil && !isPaused,
                time: currentTime,
                chapters: chapters,
                duration: duration
            )
        }
        publishProgress()
    }

    func skipChapter(forward: Bool) {
        let target = forward
            ? AudioChapters.nextTarget(in: chapters, at: currentTime)
            : AudioChapters.previousTarget(in: chapters, at: currentTime)
        guard let target else { return }
        seek(to: target)
    }

    /// Seeks the AVPlayer and holds `currentTime` on the target until this seek, and no
    /// newer one, finishes. A cancelled seek keeps the hold so the stale clock is never saved.
    private func seekMedia(_ mediaPlayer: AVPlayer, to target: TimeInterval) {
        mediaSeekToken += 1
        let token = mediaSeekToken
        pendingMediaSeekTarget = target
        currentTime = target
        let session = mediaPlaybackSession
        mediaPlayer.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] finished in
            Task { @MainActor in
                guard let self, finished, self.mediaPlaybackSession === session,
                      self.mediaSeekToken == token else { return }
                self.pendingMediaSeekTarget = nil
                self.startMediaIfAwaitingSeek()
            }
        }
    }

    private func startMediaIfAwaitingSeek() {
        guard mediaStartAwaitingSeek, !isPaused, let mediaPlayer = mediaPlaybackSession?.player else { return }
        mediaStartAwaitingSeek = false
        mediaPlayer.play()
        startProgressUpdates()
    }

    private func saveResumePosition() {
        guard let resumeKey, playingItemID != nil else { return }
        resumeStore.save(currentTime, duration: duration, for: resumeKey)
        lastResumeSaveAt = Date()
    }

    /// Clears per-item listening state. A recording that played to its end forgets its position.
    private func endLongformItem(completed: Bool = false) {
        if completed, let resumeKey { resumeStore.clear(resumeKey) }
        resumeKey = nil
        lastResumeSaveAt = nil
        chapterLoadTask?.cancel()
        chapterLoadTask = nil
        chapters = []
        sleepTimer = nil
    }

    private func loadChapters(from asset: AVAsset, itemID: String) {
        chapterLoadTask?.cancel()
        chapterLoadTask = Task { [weak self] in
            let loaded = await Self.chapters(in: asset)
            guard !Task.isCancelled, let self,
                  self.playingItemID == itemID || self.loadingItemID == itemID else { return }
            self.chapters = loaded
            self.publishProgress()
        }
    }

    /// Main-actor isolated: the asset belongs to the active player, and every load here is an await.
    static func chapters(in asset: AVAsset) async -> [AudioChapter] {
        // Tools like ffmpeg tag chapter tracks "und", which no preferred language
        // matches. The file's own locales follow the reader's, so theirs still win.
        let fileLocales = (try? await asset.load(.availableChapterLocales))?.map(\.identifier) ?? []
        let groups = (try? await asset.loadChapterMetadataGroups(
            bestMatchingPreferredLanguages: Locale.preferredLanguages + fileLocales
        )) ?? []
        var chapters: [AudioChapter] = []
        for (index, group) in groups.enumerated() {
            let start = group.timeRange.start.seconds
            guard start.isFinite else { continue }
            let titleItem = AVMetadataItem.metadataItems(
                from: group.items,
                filteredByIdentifier: .commonIdentifierTitle
            ).first
            let title = (try? await titleItem?.load(.stringValue))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            chapters.append(AudioChapter(
                title: title.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Chapter \(index + 1)"),
                start: start
            ))
        }
        return chapters.sorted { $0.start < $1.start }
    }

    // MARK: - Read aloud

    /// Playback ID for reading a timeline message aloud.
    nonisolated static func speechPlaybackItemID(forMessageID messageID: String) -> String {
        "speech-\(messageID)"
    }

    /// Forget `itemID`'s failure without stopping anything: its row left the screen.
    func dismissPlaybackFailure(itemID: String) {
        if playbackFailure?.itemID == itemID { playbackFailure = nil }
    }

    nonisolated static func messageID(fromSpeechPlaybackItemID itemID: String) -> String? {
        let prefix = "speech-"
        guard itemID.hasPrefix(prefix) else { return nil }
        return String(itemID.dropFirst(prefix.count))
    }

    /// Reads a message aloud from server-synthesized PCM, or stops it when that
    /// message is already loading or playing. Audio starts with the first
    /// passage while later passages are still being synthesized.
    func toggleSpeech(
        messageID: String,
        open: @escaping @MainActor () async throws -> SpeechAudioStream
    ) {
        let itemID = Self.speechPlaybackItemID(forMessageID: messageID)
        if playingItemID == itemID || loadingItemID == itemID {
            stop()
            return
        }
        stop()
        guard !playbackSuppressedForCapture else { return }
        let startedAtMs = ChatSessionTelemetry.nowMs()
        claimGlobalPlaybackOwnership()
        activePlaybackContext = sessionContext
        setPlaybackState(playing: nil, loading: itemID)
        speechTask = Task { [weak self] in
            await self?.playSpeech(itemID: itemID, open: open, startedAtMs: startedAtMs)
        }
    }

    private func playSpeech(
        itemID: String,
        open: @MainActor () async throws -> SpeechAudioStream,
        startedAtMs: Int64
    ) async {
        do {
            let audio = try await open()
            guard !Task.isCancelled, loadingItemID == itemID else { return }
            // A capture (dictation, a Live Voice call) took the session while the read
            // loaded. Switching it to playback would cut that capture off: stay quiet.
            guard !playbackSuppressedForCapture else {
                stop()
                return
            }
            let channels = AVAudioChannelCount(audio.channels)
            guard Self.isPlayableStreamFormat(sampleRate: audio.sampleRate, channels: channels) else {
                throw SpeechAudioStream.Failure.unsupportedFormat
            }
            try beginAudioStream(
                id: itemID,
                playbackItemID: itemID,
                sessionId: nil,
                sampleRate: audio.sampleRate,
                channels: channels
            )
            guard let format = streamFormat else { return }
            recordVoicePlaybackStart(source: "speech", mode: "manual", durationMs: max(0, ChatSessionTelemetry.nowMs() - startedAtMs))

            // Schedule about a quarter second at a time, always whole frames.
            let frameBytes = Int(channels) * 2
            let batchBytes = Int(audio.sampleRate) / 4 * frameBytes
            var pending = Data()
            func enqueue(minimumBytes: Int) {
                let usable = pending.count - pending.count % frameBytes
                guard usable >= max(minimumBytes, frameBytes),
                      let buffer = LiveVoiceCaptureEngineHelper.pcm16LEBuffer(data: pending.prefix(usable), format: format) else { return }
                pending.removeFirst(usable)
                _ = enqueueStreamPCM(buffer, streamID: itemID)
            }
            for try await chunk in audio.chunks {
                guard streamID == itemID else { return }
                pending.append(chunk)
                enqueue(minimumBytes: batchBytes)
            }
            guard streamID == itemID else { return }
            enqueue(minimumBytes: 0)
            streamReceivedDone = true
            finishAudioStreamIfDrained(id: itemID)
        } catch is CancellationError {
            // Not Now at the AI sharing question: no sound and no failure on the message.
            guard !Task.isCancelled, loadingItemID == itemID || streamID == itemID else { return }
            stopAudioStream(clearState: true)
        } catch {
            guard !Task.isCancelled, loadingItemID == itemID || streamID == itemID else { return }
            reportPlaybackFailure(itemID: itemID, source: "speech", phase: streamID == itemID ? .stream : .load, error: error)
            stopAudioStream(clearState: true)
        }
    }

    func isStreamingPlaybackActive(itemID: String) -> Bool {
        let streamPlaybackID = Self.streamingPlaybackItemID(for: itemID)
        return playingItemID == streamPlaybackID || loadingItemID == streamPlaybackID
    }

    /// Consume low-latency audio chunks emitted by Oppi/Pi extensions.
    ///
    /// Supports 16-bit little-endian PCM (`audio/pcm; codecs=s16le`) for true
    /// streaming playback. WAV stream chunks are ignored here; completed WAVs
    /// should be rendered through normal tool-result audio attachments.
    func handleAudioStream(_ stream: AudioStreamMessage, sessionId: String? = nil) {
        if suppressedAudioStreamIDs.contains(stream.id) {
            if stream.event == .done || stream.event == .error {
                suppressedAudioStreamIDs.remove(stream.id)
            }
            return
        }

        if Self.shouldSuppressAudioStreamDuringCapture(
            captureActive: playbackSuppressedForCapture,
            incomingStreamID: stream.id,
            activeStreamID: streamID
        ) {
            suppressedAudioStreamIDs.insert(stream.id)
            if stream.event == .done || stream.event == .error {
                suppressedAudioStreamIDs.remove(stream.id)
            }
            return
        }

        let playbackBehavior = stream.playbackBehavior
        guard AppPreferences.Voice.shouldAutoplay(playbackBehavior: playbackBehavior, sessionId: sessionId) else {
            if stream.event == .error, playbackBehavior == .playNow {
                logger.error("Suppressed audio stream \(stream.id, privacy: .public) reported error: \(stream.text ?? "unknown", privacy: .public)")
            }
            return
        }

        if stream.mimeType == "audio/wav" {
            handleWAVAudioStream(stream)
            return
        }

        guard stream.mimeType == "audio/pcm; codecs=s16le" else {
            if stream.event == .error {
                recordVoicePlaybackError(source: "stream_unknown", phase: .stream, errorKind: .unsupportedMime)
                logger.error("Audio stream \(stream.id, privacy: .public) failed: \(stream.text ?? "unknown", privacy: .public)")
            }
            return
        }

        switch stream.event {
        case .metadata:
            startAudioStream(
                id: stream.id,
                sessionId: sessionId,
                sampleRate: Double(stream.sampleRate ?? 24_000),
                channels: AVAudioChannelCount(stream.channels ?? 1)
            )
        case .chunk:
            appendAudioStreamChunk(stream, sessionId: sessionId)
        case .done:
            guard stream.id == streamID else { return }
            streamReceivedDone = true
            finishAudioStreamIfDrained(id: stream.id)
        case .error:
            recordVoicePlaybackError(source: "stream_pcm", phase: .stream, errorKind: .remoteError)
            logger.error("Audio stream \(stream.id, privacy: .public) failed: \(stream.text ?? "unknown", privacy: .public)")
            stopAudioStream(clearState: true)
        }
    }

    // MARK: - Private

    private func stopMediaPlaybackSession() {
        pendingMediaSeekTarget = nil
        mediaStartAwaitingSeek = false
        stopProgressUpdates()
        mediaStatusObservation?.invalidate()
        mediaStatusObservation = nil
        mediaTimeControlObservation?.invalidate()
        mediaTimeControlObservation = nil
        if let mediaEndObserver {
            NotificationCenter.default.removeObserver(mediaEndObserver)
            self.mediaEndObserver = nil
        }
        mediaPlaybackSession?.teardown()
        mediaPlaybackSession = nil
    }

    private func play(data: Data, itemID: String, mode: String, startedAtMs: Int64) throws {
        guard !playbackSuppressedForCapture else { return }
        claimGlobalPlaybackOwnership()
        stopMediaPlaybackSession()
        stopAudioStream(clearState: false)
        // Configure audio session for playback
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .default)
        try audioSession.setActive(true)

        let audioPlayer = try AVAudioPlayer(data: data)
        beginNowPlayingItem(title: Self.nowPlayingDisplayTitle())
        attachAndStartPlayer(audioPlayer, itemID: itemID, resumeKey: nil)
        recordVoicePlaybackStart(source: "data", mode: mode, durationMs: max(0, ChatSessionTelemetry.nowMs() - startedAtMs))
        logger.info("Playing audio data for item \(itemID), duration: \(audioPlayer.duration, format: .fixed(precision: 1))s")
    }

    private func play(fileURL: URL, itemID: String, mode: String, startedAtMs: Int64) throws {
        guard !playbackSuppressedForCapture else { return }
        claimGlobalPlaybackOwnership()
        stopMediaPlaybackSession()
        stopAudioStream(clearState: false)
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .default)
        try audioSession.setActive(true)

        let audioPlayer = try AVAudioPlayer(contentsOf: fileURL)
        beginNowPlayingItem(title: Self.nowPlayingDisplayTitle(fileURL: fileURL))
        attachAndStartPlayer(audioPlayer, itemID: itemID, resumeKey: fileURL.standardizedFileURL.path)
        loadChapters(from: AVURLAsset(url: fileURL), itemID: itemID)
        recordVoicePlaybackStart(source: "file", mode: mode, durationMs: max(0, ChatSessionTelemetry.nowMs() - startedAtMs))
        logger.info("Playing audio file for item \(itemID): \(fileURL.lastPathComponent, privacy: .public)")
    }

    private func play(
        source: AuthenticatedMediaSource,
        itemID: String,
        mode: String,
        track: NowPlayingTrack?,
        timedText: TimedText.LoadResult,
        timedTextLoader: (() async -> TimedText.LoadResult)?,
        startedAtMs: Int64
    ) throws {
        guard !playbackSuppressedForCapture else { return }
        claimGlobalPlaybackOwnership()
        stopMediaPlaybackSession()
        stopAudioStream(clearState: false)
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .default)
        try audioSession.setActive(true)

        let playbackSession = AuthenticatedMediaPlaybackSession(source: source)
        let player = playbackSession.player
        mediaPlaybackSession = playbackSession
        beginNowPlayingItem(
            title: Self.nowPlayingDisplayTitle(mediaURL: source.url),
            timedText: timedText
        )
        activePlaybackContext = sessionContext
        // A source's track is kept by its version too, which the first response names.
        resumeKey = source.resumeKey(servedVersion: nil)
        player.defaultRate = playbackRate
        setPlaybackState(playing: nil, loading: itemID)
        setNowPlayingTrack(track, for: itemID)
        loadChapters(from: playbackSession.asset, itemID: itemID)
        if timedText.tracks.isEmpty, let timedTextLoader {
            loadNowPlayingTimedText(for: itemID, using: timedTextLoader)
        }
        updateNowPlayingInfo(durationSeconds: nil, isLiveStream: false)

        mediaEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.mediaPlaybackSession === playbackSession else { return }
                self.endLongformItem(completed: true)
                self.stopMediaPlaybackSession()
                self.deactivatePlaybackAudioSessionIfPossible()
                self.setPlaybackState(playing: nil, loading: nil)
                self.clearGlobalPlaybackOwnershipIfNeeded()
            }
        }

        mediaStatusObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.mediaPlaybackSession === playbackSession else { return }
                switch item.status {
                case .readyToPlay:
                    let duration = item.duration.seconds
                    if source.pinsVersion {
                        self.resumeKey = source.resumeKey(servedVersion: playbackSession.servedVersion)
                    }
                    // A request that failed on the way here does not explain a later failure.
                    playbackSession.clearResponseErrorMessage()
                    self.isPaused = false
                    self.duration = duration.isFinite && duration > 0 ? duration : nil
                    self.setPlaybackState(playing: itemID, loading: nil)
                    self.updateNowPlayingInfo(
                        durationSeconds: duration.isFinite ? duration : nil,
                        isLiveStream: false
                    )
                    if let key = self.resumeKey,
                       let resumeAt = self.resumeStore.position(for: key, duration: self.duration) {
                        self.mediaStartAwaitingSeek = true
                        self.seekMedia(player, to: resumeAt)
                    } else {
                        player.play()
                        self.startProgressUpdates()
                    }
                    self.recordVoicePlaybackStart(
                        source: "media",
                        mode: mode,
                        durationMs: max(0, ChatSessionTelemetry.nowMs() - startedAtMs)
                    )
                case .failed:
                    // AVFoundation can turn the loader's error into POSIX EPERM; the loader keeps
                    // its words ("The track changed while it played").
                    self.reportPlaybackFailure(
                        itemID: itemID, source: "media", phase: .load, error: item.error,
                        reason: playbackSession.responseErrorMessage
                    )
                    self.stopMediaPlaybackSession()
                    self.deactivatePlaybackAudioSessionIfPossible()
                    self.setPlaybackState(playing: nil, loading: nil)
                    self.clearGlobalPlaybackOwnershipIfNeeded()
                case .unknown:
                    self.setPlaybackState(playing: nil, loading: itemID)
                @unknown default:
                    self.stopMediaPlaybackSession()
                    self.deactivatePlaybackAudioSessionIfPossible()
                    self.setPlaybackState(playing: nil, loading: nil)
                    self.clearGlobalPlaybackOwnershipIfNeeded()
                }
            }
        }

        // AVPlayer pauses itself for calls, Siri, lost headphones and AirPlay
        // without telling Oppi. Follow its real state so the controls and the
        // lock screen never claim it is playing.
        mediaTimeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.mediaPlaybackSession === playbackSession else { return }
                self.followMediaTimeControl(of: player)
            }
        }
    }

    /// Reads the player's status now, not the KVO change: a pause or resume made
    /// since the change was posted has already settled the state.
    private func followMediaTimeControl(of mediaPlayer: AVPlayer) {
        // Before the first play (or while a resume seek lands) the player is paused on purpose.
        guard playingItemID != nil, !mediaStartAwaitingSeek else { return }
        let status = mediaPlayer.timeControlStatus
        if status == .paused, !isPaused, !Self.hasPlayedToEnd(mediaPlayer.currentItem) {
            pausePlayback()
            if systemPause == nil { systemPause = .player(since: ProcessInfo.processInfo.systemUptime) }
            return
        }
        if status == .playing, isPaused {
            // Something outside Oppi's controls started the player again.
            isPaused = false
            systemPause = nil
            sleepTimer?.resume(now: Date())
            startProgressUpdates()
        }
        // Buffering stops the lock-screen clock; playing restarts it.
        updateNowPlayingInfo(
            durationSeconds: duration ?? lastNowPlayingDurationSeconds,
            isLiveStream: lastNowPlayingIsLiveStream
        )
    }

    /// The end-of-item observer finishes the item; reaching the end is not a pause.
    private static func hasPlayedToEnd(_ item: AVPlayerItem?) -> Bool {
        guard let item, item.duration.isNumeric else { return false }
        // Slack for a VBR MP3, whose duration through the loader is an estimate.
        return item.currentTime().seconds >= item.duration.seconds - 0.1
    }

    func handleInterruption(
        _ type: AVAudioSession.InterruptionType,
        options: AVAudioSession.InterruptionOptions
    ) {
        switch type {
        case .began:
            if playingItemID != nil, !isPaused {
                pausePlayback()
                systemPause = .interruption
            } else if case .player(let since)? = systemPause,
                      ProcessInfo.processInfo.systemUptime - since < 1 {
                // AVPlayer paused itself just before this notification arrived. An
                // older self-pause (a stall, an AirPlay receiver) is not this
                // interruption's to resume.
                systemPause = .interruption
            }
        case .ended:
            guard systemPause == .interruption else { return }
            systemPause = nil
            if options.contains(.shouldResume) { resume() }
        @unknown default:
            break
        }
    }

    /// Headphones unplugged, AirPods out, a car disconnected: stop before the
    /// speaker takes over, and never resume on our own. AVPlayer pauses itself
    /// here; AVAudioPlayer and the PCM graph would keep playing aloud.
    func handleOutputRouteLost() {
        pausePlayback()
        systemPause = nil
    }

    private func attachAndStartPlayer(_ audioPlayer: AVAudioPlayer, itemID: String, resumeKey: String?) {
        let playerID = ObjectIdentifier(audioPlayer)
        let delegate = PlaybackDelegate { [weak self] completed in
            Task { @MainActor in
                // A late callback from a replaced player must not end the next item.
                guard let self, self.player.map(ObjectIdentifier.init) == playerID else { return }
                self.handleDataPlaybackFinished(completed: completed)
            }
        }
        audioPlayer.delegate = delegate
        #if DEBUG
        if TestLaunchContract.silencesAudioOutput { audioPlayer.volume = 0 }
        #endif

        self.player = audioPlayer
        self.playbackDelegate = delegate
        activePlaybackContext = sessionContext
        isPaused = false
        currentTime = 0
        duration = audioPlayer.duration.isFinite && audioPlayer.duration > 0 ? audioPlayer.duration : nil
        self.resumeKey = resumeKey
        if let resumeKey, let resumeAt = resumeStore.position(for: resumeKey, duration: duration) {
            audioPlayer.currentTime = resumeAt
            currentTime = resumeAt
        }
        // Rate must be enabled before the player prepares.
        audioPlayer.enableRate = true
        audioPlayer.rate = playbackRate
        setPlaybackState(playing: itemID, loading: nil)

        audioPlayer.play()
        // After play(): the lock-screen rate reads whether the player really runs.
        updateNowPlayingInfo(durationSeconds: audioPlayer.duration, isLiveStream: false)
        startProgressUpdates()
    }

    /// `completed` is false for a decode error or an unsuccessful finish, which keep the bookmark.
    private func handleDataPlaybackFinished(completed: Bool) {
        if !completed {
            if let player { currentTime = player.currentTime }
            saveResumePosition()
        }
        endLongformItem(completed: completed)
        stopProgressUpdates()
        player = nil
        playbackDelegate = nil
        nowPlayingItemTitle = nil
        nowPlayingTimedText = .empty
        isNowPlayingTimedTextLoading = false
        deactivatePlaybackAudioSessionIfPossible()
        setPlaybackState(playing: nil, loading: nil)
        clearGlobalPlaybackOwnershipIfNeeded()
    }

    private func handleWAVAudioStream(_ stream: AudioStreamMessage) {
        switch stream.event {
        case .chunk, .done:
            guard let base64 = stream.audioBase64,
                  let data = Data(base64Encoded: base64),
                  !data.isEmpty,
                  data.count <= 10 * 1024 * 1024 else {
                return
            }
            toggleDataPlayback(data: data, itemID: Self.streamingPlaybackItemID(for: stream.id), mode: "autoplay")
        case .error:
            recordVoicePlaybackError(source: "stream_wav", phase: .stream, errorKind: .remoteError)
            logger.error("Audio stream \(stream.id, privacy: .public) failed: \(stream.text ?? "unknown", privacy: .public)")
            stopAudioStream(clearState: true)
        case .metadata:
            break
        }
    }

    private func startAudioStream(id: String, sessionId: String?, sampleRate: Double, channels: AVAudioChannelCount) {
        let startedAtMs = ChatSessionTelemetry.nowMs()
        guard Self.isPlayableStreamFormat(sampleRate: sampleRate, channels: channels) else {
            recordVoicePlaybackError(source: "stream_pcm", phase: .start, errorKind: .invalidFormat)
            logger.error("Ignoring invalid audio stream format: \(sampleRate)Hz \(channels)ch")
            return
        }
        stop()
        do {
            try beginAudioStream(
                id: id,
                playbackItemID: Self.streamingPlaybackItemID(for: id),
                sessionId: sessionId,
                sampleRate: sampleRate,
                channels: channels
            )
            recordVoicePlaybackStart(source: "stream_pcm", mode: "autoplay", durationMs: max(0, ChatSessionTelemetry.nowMs() - startedAtMs))
        } catch {
            recordVoicePlaybackError(source: "stream_pcm", phase: .start, error: error)
            logger.error("Audio stream start failed: \(error.localizedDescription)")
            stopAudioStream(clearState: true)
        }
    }

    private static func isPlayableStreamFormat(sampleRate: Double, channels: AVAudioChannelCount) -> Bool {
        (8_000...48_000).contains(sampleRate) && (channels == 1 || channels == 2)
    }

    /// Starts the live PCM graph for `id` and reports `playbackItemID` as playing.
    /// The caller has already stopped whatever played before, and on a throw
    /// reports the failure and clears the partial graph with `stopAudioStream`.
    private func beginAudioStream(
        id: String,
        playbackItemID: String,
        sessionId: String?,
        sampleRate: Double,
        channels: AVAudioChannelCount
    ) throws {
        claimGlobalPlaybackOwnership()
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .default)
        try audioSession.setActive(true)

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else {
            throw SpeechAudioStream.Failure.unsupportedFormat
        }

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        #if DEBUG
        if TestLaunchContract.silencesAudioOutput { engine.mainMixerNode.outputVolume = 0 }
        #endif
        try engine.start()
        node.play()

        streamEngine = engine
        streamNode = node
        streamFormat = format
        streamID = id
        streamSessionID = sessionId ?? sessionContext?.sessionID
        streamPendingBuffers = []
        streamReceivedDone = false
        streamEngineGeneration &+= 1
        observeStreamConfigurationChanges(engine)
        beginNowPlayingItem(title: Self.nowPlayingFallbackTitle)
        activePlaybackContext = sessionContext
        setPlaybackState(playing: playbackItemID, loading: nil)
        updateNowPlayingInfo(durationSeconds: nil, isLiveStream: true)
    }

    private func appendAudioStreamChunk(_ stream: AudioStreamMessage, sessionId: String?) {
        if streamID != stream.id {
            startAudioStream(
                id: stream.id,
                sessionId: sessionId,
                sampleRate: Double(stream.sampleRate ?? 24_000),
                channels: AVAudioChannelCount(stream.channels ?? 1)
            )
        } else if streamSessionID == nil {
            streamSessionID = sessionId ?? sessionContext?.sessionID
        }

        guard streamNode != nil,
              let format = streamFormat,
              let base64 = stream.audioBase64,
              let data = Data(base64Encoded: base64),
              !data.isEmpty else {
            return
        }

        guard data.count <= 384 * 1024 else {
            recordVoicePlaybackError(source: "stream_pcm", phase: .chunk, errorKind: .oversizedChunk)
            logger.error("Ignoring oversized audio stream chunk: \(data.count) bytes")
            return
        }

        guard let buffer = LiveVoiceCaptureEngineHelper.pcm16LEBuffer(data: data, format: format) else {
            recordVoicePlaybackError(source: "stream_pcm", phase: .chunk, errorKind: .decode)
            logger.error("Failed to decode audio stream PCM chunk")
            return
        }

        _ = enqueueStreamPCM(buffer, streamID: stream.id)
    }

    private func enqueueStreamPCM(_ buffer: AVAudioPCMBuffer, streamID: String) -> UUID {
        let pending = PendingStreamBuffer(token: UUID(), buffer: buffer)
        streamPendingBuffers.append(pending)
        // A new chunk or resume can beat the configuration notification too.
        // Keep it for rescheduling; never play a node on a stopped graph.
        guard let node = streamNode, ensureStreamEngineIsRunning() else { return pending.token }
        scheduleStreamBuffer(pending, on: node, streamID: streamID, generation: streamEngineGeneration)
        if Self.shouldStartStreamNode(isPaused: isPaused, isNodePlaying: node.isPlaying) {
            node.play()
        }
        return pending.token
    }

    private func ensureStreamEngineIsRunning() -> Bool {
        guard streamEngine?.isRunning == true, !streamGenerationInvalidated else {
            streamGenerationInvalidated = true
            beginStreamConfigurationChange(generation: streamEngineGeneration)
            return false
        }
        return true
    }

    nonisolated static func shouldStartStreamNode(isPaused: Bool, isNodePlaying: Bool) -> Bool {
        !isPaused && !isNodePlaying
    }

    nonisolated static func shouldSuppressAudioStreamDuringCapture(
        captureActive: Bool,
        incomingStreamID: String,
        activeStreamID: String?
    ) -> Bool {
        captureActive && incomingStreamID != activeStreamID
    }

    private func recordVoicePlaybackStart(source: String, mode: String, durationMs: Int64) {
        Telemetry.record(
            AppVoicePlaybackStart(
                durationMs: Double(max(0, durationMs)),
                playbackSource: source,
                playbackMode: mode
            )
        )
    }

    private func reportPlaybackFailure(
        itemID: String,
        source: String,
        phase: AppVoicePlaybackError.Phase,
        error: Error?,
        reason: String? = nil
    ) {
        recordVoicePlaybackError(source: source, phase: phase, error: error)
        let nsError = error as NSError?
        let underlying = nsError?.userInfo[NSUnderlyingErrorKey] as? NSError
        playbackFailure = PlaybackFailure(
            itemID: itemID,
            reason: reason
                ?? nsError?.localizedFailureReason
                ?? nsError?.localizedDescription
                ?? String(localized: "The audio could not be loaded.")
        )
        logger.error("Audio \(source, privacy: .public) playback failed (\(phase.rawValue, privacy: .public)): \(nsError?.localizedDescription ?? "unknown")")
        ClientLog.warning("AudioPlayer", "Audio playback failed", metadata: [
            "source": source,
            "phase": phase.rawValue,
            "error_domain": nsError?.domain ?? "",
            "error_code": nsError.map { String($0.code) } ?? "",
            "underlying_domain": underlying?.domain ?? "",
            "underlying_code": underlying.map { String($0.code) } ?? "",
        ])
    }

    private func recordVoicePlaybackError(
        source: String,
        phase: AppVoicePlaybackError.Phase,
        error: Error? = nil,
        errorKind: TelemetryTag.ErrorKind? = nil
    ) {
        Telemetry.record(
            AppVoicePlaybackError(
                playbackSource: source,
                phase: phase,
                errorKind: errorKind ?? error.map(TelemetryErrorKind.classify) ?? .other
            )
        )
    }

    private func scheduleStreamBuffer(
        _ pending: PendingStreamBuffer,
        on node: AVAudioPlayerNode,
        streamID: String,
        generation: Int
    ) {
        // The default overload means dataConsumed and may fire before rendering.
        // Even dataPlayedBack fires on stop. Inspect the graph on MainActor, not
        // inside this callback: stop can hold AVFoundation locks while calling it.
        // Only this owner restarts a graph, and every restart changes generation.
        node.scheduleBuffer(pending.buffer, completionCallbackType: .dataPlayedBack) { [weak self, token = pending.token] callbackType in
            Task { @MainActor in
                guard let self, self.streamEngineGeneration == generation else { return }
                self.handleStreamBufferCompletion(
                    token: token,
                    streamID: streamID,
                    generation: generation,
                    callbackType: callbackType,
                    engineIsRunning: self.streamEngine?.isRunning == true
                )
            }
        }
    }

    private func handleStreamBufferCompletion(
        token: UUID, streamID: String, generation: Int,
        callbackType: AVAudioPlayerNodeCompletionCallbackType,
        engineIsRunning: Bool
    ) {
        guard self.streamID == streamID, streamEngineGeneration == generation else { return }
        guard callbackType == .dataPlayedBack else { return }
        // A stopped graph invalidates this entire generation. Never retire these
        // samples, even if the configuration notification has not arrived yet.
        guard engineIsRunning, !streamGenerationInvalidated else {
            streamGenerationInvalidated = true
            beginStreamConfigurationChange(generation: generation)
            return
        }
        if streamConfigurationChangePending {
            streamCompletionsDuringConfigurationChange.insert(token)
            return
        }
        streamPendingBuffers.removeAll { $0.token == token }
        finishAudioStreamIfDrained(id: streamID)
    }

    private func observeStreamConfigurationChanges(_ engine: AVAudioEngine) {
        if let streamConfigurationObserver {
            NotificationCenter.default.removeObserver(streamConfigurationObserver)
        }
        let observedGeneration = streamEngineGeneration
        streamConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated {
                self?.beginStreamConfigurationChange(generation: observedGeneration)
            }
        }
    }

    private func beginStreamConfigurationChange(generation: Int) {
        guard streamEngineGeneration == generation else { return }
        streamConfigurationChangePending = true
        scheduleStreamEngineRebuild(generation: generation)
    }

    private func scheduleStreamEngineRebuild(generation: Int) {
        guard !streamRebuildScheduled else { return }
        streamRebuildScheduled = true
        Task { @MainActor [weak self] in
            // Rebuild after the AVFoundation notification callback and any
            // stop-driven buffer completions have returned to the main actor.
            await Task.yield()
            guard let self else { return }
            self.finishStreamConfigurationChange(
                generation: generation,
                engineIsRunning: self.streamEngine?.isRunning == true
            )
        }
    }

    private func finishStreamConfigurationChange(generation: Int, engineIsRunning: Bool) {
        guard streamEngineGeneration == generation else { return }
        streamRebuildScheduled = false
        streamConfigurationChangePending = false
        let completedTokens = streamCompletionsDuringConfigurationChange
        streamCompletionsDuringConfigurationChange.removeAll()
        if engineIsRunning && !streamGenerationInvalidated {
            streamPendingBuffers.removeAll { completedTokens.contains($0.token) }
            if let id = streamID { finishAudioStreamIfDrained(id: id) }
        } else {
            // Keep every pending buffer: stop-driven completions do not prove
            // playback, and the replacement graph must reschedule them.
            rebuildCurrentAudioStreamEngine()
        }
    }

    private func rebuildCurrentAudioStreamEngine() {
        guard let id = streamID, let format = streamFormat else { return }
        streamEngineGeneration &+= 1
        let generation = streamEngineGeneration
        streamConfigurationChangePending = false
        streamGenerationInvalidated = false
        streamCompletionsDuringConfigurationChange.removeAll()
        streamNode?.stop()
        streamEngine?.stop()
        if let streamConfigurationObserver {
            NotificationCenter.default.removeObserver(streamConfigurationObserver)
            self.streamConfigurationObserver = nil
        }

        do {
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            #if DEBUG
            if TestLaunchContract.silencesAudioOutput { engine.mainMixerNode.outputVolume = 0 }
            #endif
            try engine.start()
            streamEngine = engine
            streamNode = node
            observeStreamConfigurationChanges(engine)
            for pending in streamPendingBuffers {
                scheduleStreamBuffer(pending, on: node, streamID: id, generation: generation)
            }
            if !isPaused {
                node.play()
            }
            ClientLog.info("AudioPlayer", "Rebuilt PCM playback after audio configuration change", metadata: [
                "stream_id": id,
                "pending_buffers": String(streamPendingBuffers.count),
            ])
        } catch {
            ClientLog.error("AudioPlayer", "PCM playback rebuild failed", metadata: [
                "error_domain": (error as NSError).domain,
                "error_code": String((error as NSError).code),
            ])
            stopAudioStream(clearState: true)
        }
    }

    private func finishAudioStreamIfDrained(id: String) {
        guard streamID == id, streamReceivedDone, streamPendingBuffers.isEmpty else { return }
        stopAudioStream(clearState: true)
    }

    private func stopAudioStream(clearState: Bool) {
        streamEngineGeneration &+= 1
        streamRebuildScheduled = false
        streamConfigurationChangePending = false
        streamGenerationInvalidated = false
        streamCompletionsDuringConfigurationChange.removeAll()
        if let streamConfigurationObserver {
            NotificationCenter.default.removeObserver(streamConfigurationObserver)
            self.streamConfigurationObserver = nil
        }
        streamNode?.stop()
        streamEngine?.stop()
        streamEngine = nil
        streamNode = nil
        streamFormat = nil
        streamID = nil
        streamSessionID = nil
        streamPendingBuffers = []
        streamReceivedDone = false
        if clearState {
            deactivatePlaybackAudioSessionIfPossible()
            setPlaybackState(playing: nil, loading: nil)
            clearGlobalPlaybackOwnershipIfNeeded()
        }
    }

    private func deactivatePlaybackAudioSessionIfPossible() {
        let audioSession = AVAudioSession.sharedInstance()
        guard Self.ownsPlaybackAudioSession(category: audioSession.category) else {
            return
        }

        do {
            try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            logger.debug("Playback audio session deactivation skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func ownsPlaybackAudioSession(category: AVAudioSession.Category) -> Bool {
        category == .playback
    }

    // periphery:ignore - test seam used by AudioPlayer/ConnectionCoordinator lifecycle tests
    var _isProgressTimerRunningForTesting: Bool { progressTimer != nil }

    // periphery:ignore - the simulator cannot make the system pause AVPlayer;
    // AudioPlayerSystemPauseTests pauses this real player from outside instead
    var _mediaPlayerForTesting: AVPlayer? { mediaPlaybackSession?.player }

    // periphery:ignore - test seam used by AudioPlayerServiceLifecycleTests
    var _outputGainForTesting: Float? { player?.volume ?? streamEngine?.mainMixerNode.outputVolume }

    // periphery:ignore - test seam used by audio completion tests
    func _finishDataPlaybackForTesting() {
        handleDataPlaybackFinished(completed: true)
    }

    // periphery:ignore - test seam used by audio skip clamp tests
    func _setProgressForTesting(currentTime: TimeInterval, duration: TimeInterval?) {
        self.currentTime = currentTime
        self.duration = duration
    }

    // periphery:ignore - test seam used by AudioPlayer/ConnectionCoordinator lifecycle tests
    func _setPlaybackStateForTesting(playing: String?, loading: String?) {
        if playing != nil || loading != nil, playingItemID == nil, loadingItemID == nil {
            activePlaybackContext = sessionContext
        }
        setPlaybackState(playing: playing, loading: loading)
        if playing == nil, loading == nil, streamID == nil {
            activePlaybackContext = nil
            nowPlayingItemTitle = nil
            nowPlayingTimedText = .empty
            isNowPlayingTimedTextLoading = false
            timedTextLoadTask?.cancel()
            timedTextLoadTask = nil
        }
    }

    // periphery:ignore - test seam used by Now Playing title tests
    func _setNowPlayingItemTitleForTesting(_ title: String?) {
        nowPlayingItemTitle = title
    }

    // periphery:ignore - test seam used by AudioPlayerServiceLifecycleTests
    func _startPCMStreamForTesting(id: String = "test-stream") {
        startAudioStream(id: id, sessionId: nil, sampleRate: 24_000, channels: 1)
    }

    // periphery:ignore - test seam used by AudioPlayerServiceLifecycleTests
    func _rebuildPCMStreamForTesting() {
        rebuildCurrentAudioStreamEngine()
    }

    // periphery:ignore - test seam used by AudioPlayerServiceLifecycleTests
    func _appendUnscheduledPCMBufferForTesting() -> UUID {
        guard let format = streamFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1) else {
            preconditionFailure("PCM test stream is not active")
        }
        buffer.frameLength = 1
        let pending = PendingStreamBuffer(token: UUID(), buffer: buffer)
        streamPendingBuffers.append(pending)
        return pending.token
    }

    // periphery:ignore - test seam used by AudioPlayerServiceLifecycleTests
    func _beginPCMConfigurationChangeForTesting(generation: Int) {
        beginStreamConfigurationChange(generation: generation)
    }

    // periphery:ignore - test seam used by AudioPlayerServiceLifecycleTests
    func _completePCMBufferForTesting(
        token: UUID, streamID: String, generation: Int,
        callbackType: AVAudioPlayerNodeCompletionCallbackType = .dataPlayedBack,
        engineIsRunning: Bool = true
    ) {
        handleStreamBufferCompletion(
            token: token, streamID: streamID, generation: generation,
            callbackType: callbackType, engineIsRunning: engineIsRunning
        )
    }

    // periphery:ignore - schedules real PCM through the production path without autoplay preferences
    func _schedulePCMForTesting(_ data: Data) -> UUID? {
        guard streamNode != nil, let format = streamFormat, let id = streamID,
              let buffer = LiveVoiceCaptureEngineHelper.pcm16LEBuffer(data: data, format: format) else { return nil }
        return enqueueStreamPCM(buffer, streamID: id)
    }

    // periphery:ignore - simulates a hardware-stopped graph before its notification arrives
    func _stopPCMEngineForTesting() {
        streamEngine?.stop()
    }

    // periphery:ignore - proves recovery retains samples, not just a token
    var _pendingPCMSamplesForTesting: [[Float]] {
        streamPendingBuffers.map { pending in
            guard let samples = pending.buffer.floatChannelData?[0] else { return [] }
            return Array(UnsafeBufferPointer(start: samples, count: Int(pending.buffer.frameLength)))
        }
    }

    // periphery:ignore - test seam used by AudioPlayerServiceLifecycleTests
    func _finishPCMConfigurationChangeForTesting(generation: Int, engineIsRunning: Bool) {
        finishStreamConfigurationChange(generation: generation, engineIsRunning: engineIsRunning)
    }

    // periphery:ignore - test seam used by AudioPlayerServiceLifecycleTests
    func _setPausedForTesting(_ paused: Bool) {
        isPaused = paused
    }

    // periphery:ignore - test seam used by AudioPlayerServiceLifecycleTests
    var _streamEngineGenerationForTesting: Int { streamEngineGeneration }

    // periphery:ignore - test seam used by AudioPlayerServiceLifecycleTests
    var _pendingPCMBufferCountForTesting: Int { streamPendingBuffers.count }

    // periphery:ignore - test seam used by websocket/audio lifecycle tests
    func _setLiveTransportPlaybackForTesting(sessionID: String?, streamID: String = "test-stream", receivedDone: Bool = false) {
        if let sessionID {
            self.streamID = streamID
            streamSessionID = sessionID
            streamReceivedDone = receivedDone
            activePlaybackContext = SessionContext(
                sessionID: sessionID,
                sessionTitle: "Test Session",
                modelID: nil
            )
            setPlaybackState(playing: Self.streamingPlaybackItemID(for: streamID), loading: nil)
        } else {
            self.streamID = nil
            streamSessionID = nil
            streamReceivedDone = false
            setPlaybackState(playing: nil, loading: nil)
            activePlaybackContext = nil
        }
    }

    private func setPlaybackState(playing: String?, loading: String?) {
        let previousPlaying = playingItemID
        let previousLoading = loadingItemID
        guard previousPlaying != playing || previousLoading != loading else {
            return
        }

        playingItemID = playing
        loadingItemID = loading

        NotificationCenter.default.post(
            name: Self.stateDidChangeNotification,
            object: self,
            userInfo: [
                Self.previousPlayingItemIDUserInfoKey: previousPlaying ?? "",
                Self.playingItemIDUserInfoKey: playing ?? "",
                Self.previousLoadingItemIDUserInfoKey: previousLoading ?? "",
                Self.loadingItemIDUserInfoKey: loading ?? "",
            ]
        )
    }

    private func claimGlobalPlaybackOwnership() {
        if let activeOwner = Self.activePlaybackOwner, activeOwner !== self {
            activeOwner.stop()
        }
        Self.silenceExternalPlayback()
        Self.installRemoteCommandTargetsIfNeeded()
        Self.installAudioSessionObserversIfNeeded()
        Self.activePlaybackOwner = self
    }

    private func clearGlobalPlaybackOwnershipIfNeeded() {
        guard Self.activePlaybackOwner === self, !hasActivePlayback else {
            return
        }
        Self.activePlaybackOwner = nil
        activePlaybackContext = nil
        nowPlayingItemTitle = nil
        nowPlayingTimedText = .empty
        isNowPlayingTimedTextLoading = false
        timedTextLoadTask?.cancel()
        timedTextLoadTask = nil
        lastNowPlayingDurationSeconds = nil
        lastNowPlayingIsLiveStream = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        Self.setRemoteSeekingEnabled(false)
    }

    private func startProgressUpdates() {
        stopProgressUpdates()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.publishProgress()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
        if let mediaPlayer = mediaPlaybackSession?.player {
            mediaTimeObserver = mediaPlayer.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
                queue: .main
            ) { [weak self] time in
                Task { @MainActor in
                    guard let self else { return }
                    if time.seconds.isFinite, self.pendingMediaSeekTarget == nil {
                        self.currentTime = time.seconds
                    }
                    self.publishProgress()
                }
            }
        }
        publishProgress()
    }

    private func stopProgressUpdates() {
        progressTimer?.invalidate()
        progressTimer = nil
        if let mediaTimeObserver, let mediaPlayer = mediaPlaybackSession?.player {
            mediaPlayer.removeTimeObserver(mediaTimeObserver)
        }
        mediaTimeObserver = nil
    }

    private func publishProgress() {
        if let player {
            currentTime = player.currentTime
            duration = player.duration.isFinite && player.duration > 0 ? player.duration : duration
        } else if let mediaPlayer = mediaPlaybackSession?.player {
            let elapsed = mediaPlayer.currentTime().seconds
            if elapsed.isFinite, pendingMediaSeekTarget == nil {
                currentTime = elapsed
            }
            let itemDuration = mediaPlayer.currentItem?.duration.seconds
            if let itemDuration, itemDuration.isFinite, itemDuration > 0 {
                duration = itemDuration
            }
        }
        if playingItemID != nil, !isPaused {
            let now = Date()
            if let sleepTimer, sleepTimer.shouldPause(now: now, time: currentTime) {
                self.sleepTimer = nil
                pause()
                return
            }
            if resumeKey != nil, now.timeIntervalSince(lastResumeSaveAt ?? .distantPast) >= 15 {
                saveResumePosition()
            }
        }
        NotificationCenter.default.post(
            name: Self.stateDidChangeNotification,
            object: self,
            userInfo: [
                Self.playingItemIDUserInfoKey: playingItemID ?? "",
                Self.loadingItemIDUserInfoKey: loadingItemID ?? "",
            ]
        )
    }

    // MARK: - Now Playing metadata

    nonisolated private static func fileName(fromPath path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let name = (trimmed as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "/", name != "." else { return nil }
        return name
    }

    nonisolated private static func fileName(fromMediaURL url: URL) -> String? {
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let pathValue = components.queryItems?.first(where: { $0.name == "path" })?.value,
           let name = fileName(fromPath: pathValue) {
            return name
        }
        let last = url.lastPathComponent
        guard last.contains("."), last != ".", !last.hasPrefix(".") else { return nil }
        return fileName(fromPath: last)
    }

    private func beginNowPlayingItem(
        title: String?,
        timedText: TimedText.LoadResult = .empty
    ) {
        timedTextLoadTask?.cancel()
        timedTextLoadTask = nil
        nowPlayingItemTitle = title
        nowPlayingTimedText = timedText
        isNowPlayingTimedTextLoading = false
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkTask = nil
        nowPlayingTrack = nil
        nowPlayingArtwork = nil
    }

    /// Names the playing file from its tags and shows its cover on the lock
    /// screen. A surface calls this again when the file's headers arrive after
    /// playback started; another item's call is ignored.
    func setNowPlayingTrack(_ track: NowPlayingTrack?, for itemID: String) {
        guard playingItemID == itemID || loadingItemID == itemID, let track,
              !track.isSame(as: nowPlayingTrack) else { return }
        let needsArtwork = !track.hasSameArtwork(as: nowPlayingTrack) || nowPlayingArtwork == nil
        nowPlayingTrack = track
        if needsArtwork {
            nowPlayingArtworkTask?.cancel()
            nowPlayingArtworkTask = track.artwork.map { request in
                Task { [weak self] in
                    let image = await AudioArtworkStore.shared.artwork(for: request).image
                    guard let self, !Task.isCancelled else { return }
                    nowPlayingArtwork = Self.lockScreenArtwork(image)
                    refreshNowPlayingInfo()
                }
            }
        }
        refreshNowPlayingInfo()
    }

    /// MediaPlayer asks for the image on its own queue: the handler must not
    /// inherit the main actor, or Swift's isolation check traps there.
    nonisolated private static func lockScreenArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }

    private func refreshNowPlayingInfo() {
        guard hasActivePlayback else { return }
        updateNowPlayingInfo(durationSeconds: lastNowPlayingDurationSeconds, isLiveStream: lastNowPlayingIsLiveStream)
    }

    func setNowPlayingTimedText(_ timedText: TimedText.LoadResult, for itemID: String) {
        guard playingItemID == itemID || loadingItemID == itemID else { return }
        timedTextLoadTask?.cancel()
        timedTextLoadTask = nil
        nowPlayingTimedText = timedText
        isNowPlayingTimedTextLoading = false
    }

    /// The playback service owns this task so subtitles can finish loading after
    /// the row or file view that started playback has disappeared.
    func loadNowPlayingTimedText(
        for itemID: String,
        using loader: @escaping () async -> TimedText.LoadResult
    ) {
        timedTextLoadTask?.cancel()
        timedTextLoadTask = nil
        isNowPlayingTimedTextLoading = false
        guard playingItemID == itemID || loadingItemID == itemID else { return }

        isNowPlayingTimedTextLoading = true
        timedTextLoadTask = Task { [weak self] in
            let loaded = await loader()
            guard !Task.isCancelled, let self else { return }
            setNowPlayingTimedText(loaded, for: itemID)
        }
    }

    private func updateNowPlayingInfo(
        durationSeconds: Double?,
        isLiveStream: Bool,
        playbackRate overrideRate: Float? = nil,
        elapsed: TimeInterval? = nil
    ) {
        // Live PCM streams always play at normal speed; everything else uses the listening speed.
        let listeningRate: Float = streamID != nil ? 1 : self.playbackRate
        // The lock screen advances its clock from this rate, so it is 0 whenever
        // audio is not actually advancing (paused by anyone, loading, buffering).
        let playbackRate = overrideRate ?? (isOutputAdvancing ? listeningRate : 0)
        lastNowPlayingDurationSeconds = durationSeconds
        lastNowPlayingIsLiveStream = isLiveStream

        let mediaPlayer = mediaPlaybackSession?.player
        guard player != nil || streamID != nil || mediaPlayer != nil else {
            return
        }

        let mediaElapsed = mediaPlayer?.currentTime().seconds
        let elapsedPlaybackTime = elapsed
            ?? player?.currentTime
            ?? (mediaElapsed?.isFinite == true ? mediaElapsed ?? 0 : 0)
        let presentation = nowPlayingPresentation
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: presentation?.title ?? Self.nowPlayingFallbackTitle,
            MPMediaItemPropertyArtist: presentation?.subtitle ?? Self.nowPlayingFallbackArtist,
            MPMediaItemPropertyAlbumTitle: nowPlayingTrack.map { $0.album ?? "" } ?? "Voice reply",
            MPNowPlayingInfoPropertyPlaybackRate: playbackRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: listeningRate,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedPlaybackTime,
        ]
        if let chapterIndex = AudioChapters.index(in: chapters, at: elapsedPlaybackTime) {
            info[MPNowPlayingInfoPropertyChapterNumber] = chapterIndex
            info[MPNowPlayingInfoPropertyChapterCount] = chapters.count
        }
        if let durationSeconds {
            info[MPMediaItemPropertyPlaybackDuration] = durationSeconds
        }
        if isLiveStream {
            info[MPNowPlayingInfoPropertyIsLiveStream] = true
        }
        if let nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        Self.setRemoteSeekingEnabled(AudioPlaybackSeek.isSeekable(duration: durationSeconds))
        MPRemoteCommandCenter.shared().changePlaybackRateCommand.isEnabled = streamID == nil
    }

    private var isOutputAdvancing: Bool {
        guard !isPaused else { return false }
        if let mediaPlayer = mediaPlaybackSession?.player { return mediaPlayer.timeControlStatus == .playing }
        if let player { return player.isPlaying }
        return streamID != nil
    }

    private static func streamingPlaybackItemID(for streamID: String) -> String {
        "audio-stream-\(streamID)"
    }
}

// MARK: - Read aloud

/// Server-synthesized speech for one message (`POST /speech`).
struct SpeechAudioStream: Sendable {
    enum Failure: LocalizedError {
        case unsupportedFormat

        var errorDescription: String? {
            String(localized: "The server sent audio this device can't play.")
        }
    }

    let sampleRate: Double
    let channels: Int
    /// 16-bit little-endian PCM in arbitrary-size pieces, in playback order.
    /// Ends with an error when the server stops before the message is done.
    let chunks: AsyncThrowingStream<Data, Error>
}

// MARK: - Delegate

private final class PlaybackDelegate: NSObject, AVAudioPlayerDelegate, Sendable {
    /// `true` only when the file played to its end.
    private let onFinish: @Sendable (Bool) -> Void

    init(onFinish: @escaping @Sendable (Bool) -> Void) {
        self.onFinish = onFinish
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish(flag)
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        onFinish(false)
    }
}
