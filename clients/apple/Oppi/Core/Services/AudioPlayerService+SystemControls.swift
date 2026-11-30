import AVFoundation
import MediaPlayer

/// Sound the app plays outside `AudioPlayerService`, such as a live stream's. It holds the same
/// one now-playing slot: claiming it stops this service's playback, this service's next playback
/// silences it, and while it holds the slot the lock screen's commands and the audio session's
/// interruptions reach it. It writes its own Now Playing info.
@MainActor
protocol ExternalPlaybackOwner: AnyObject {
    /// Other playback took the slot: go silent, and leave Now Playing to it.
    func yieldPlayback()
    /// The lock screen or Control Center: play, pause, stop.
    func remotePlay()
    func remotePause()
    func remoteStop()
    /// It holds the slot but plays nothing: Play, not Pause, is what toggling does.
    var isRemotePaused: Bool { get }
    func handleInterruption(_ type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions)
    /// Headphones out, a car gone: stop before the speaker takes over, and stay stopped.
    func handleOutputRouteLost()
}

/// Process-wide inputs that reach whichever player owns playback: lock-screen and
/// Control Center commands, and the system's own audio-session events.
extension AudioPlayerService {
    private static var remoteCommandTargetsInstalled = false
    private static var audioSessionObserversInstalled = false
    /// The sound outside this service that holds the slot now, if any.
    private(set) static weak var externalPlaybackOwner: (any ExternalPlaybackOwner)?

    /// `owner` starts its sound: this service's playback stops, another outside owner goes
    /// silent, and the lock screen's commands reach `owner` until it releases the slot or
    /// other playback takes it.
    static func claimPlayback(for owner: any ExternalPlaybackOwner) {
        if let previous = externalPlaybackOwner, previous !== owner { previous.yieldPlayback() }
        activePlaybackOwner?.stop()
        installRemoteCommandTargetsIfNeeded()
        installAudioSessionObserversIfNeeded()
        externalPlaybackOwner = owner
        // Live: nothing to seek, skip, or speed up.
        setRemoteSeekingEnabled(false)
        MPRemoteCommandCenter.shared().changePlaybackRateCommand.isEnabled = false
    }

    /// `owner` is done with the slot; its Now Playing info goes with it. A no-op once another
    /// took the slot.
    static func releasePlayback(for owner: any ExternalPlaybackOwner) {
        guard externalPlaybackOwner === owner else { return }
        externalPlaybackOwner = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    /// This service starts playback: the outside owner, if any, goes silent.
    static func silenceExternalPlayback() {
        guard let owner = externalPlaybackOwner else { return }
        externalPlaybackOwner = nil
        owner.yieldPlayback()
    }

    /// AVAudioSession is process-wide, so one observer pair serves whichever
    /// player owns playback. Installed for the process lifetime.
    static func installAudioSessionObserversIfNeeded() {
        guard !audioSessionObserversInstalled else { return }
        audioSessionObserversInstalled = true
        let center = NotificationCenter.default
        _ = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { note in
            guard let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:)) else { return }
            let options = AVAudioSession.InterruptionOptions(
                rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            )
            MainActor.assumeIsolated {
                Self.activePlaybackOwner?.handleInterruption(type, options: options)
                Self.externalPlaybackOwner?.handleInterruption(type, options: options)
            }
        }
        _ = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { note in
            // Dictation's category and input switches arrive with other reasons
            // (VoiceInputManager relies on the same distinction); only a vanished
            // output pauses playback.
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            guard reason == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated {
                Self.activePlaybackOwner?.handleOutputRouteLost()
                Self.externalPlaybackOwner?.handleOutputRouteLost()
            }
        }
    }

    static func setRemoteSeekingEnabled(_ enabled: Bool) {
        let center = MPRemoteCommandCenter.shared()
        center.changePlaybackPositionCommand.isEnabled = enabled
        center.skipForwardCommand.isEnabled = enabled
        center.skipBackwardCommand.isEnabled = enabled
    }

    static func installRemoteCommandTargetsIfNeeded() {
        guard !remoteCommandTargetsInstalled else { return }
        remoteCommandTargetsInstalled = true

        let center = MPRemoteCommandCenter.shared()
        let stopHandler: (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus = { _ in
            Task { @MainActor in
                if let external = Self.externalPlaybackOwner { return external.remoteStop() }
                Self.activePlaybackOwner?.stop()
            }
            return .success
        }

        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.stopCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        center.changePlaybackRateCommand.supportedPlaybackRates = AudioPlaybackRate.options.map { NSNumber(value: $0) }
        center.changePlaybackRateCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            let rate = event.playbackRate
            Task { @MainActor in
                Self.activePlaybackOwner?.setPlaybackRate(rate)
            }
            return .success
        }
        center.playCommand.addTarget { _ in
            Task { @MainActor in
                if let external = Self.externalPlaybackOwner { return external.remotePlay() }
                Self.activePlaybackOwner?.resume()
            }
            return .success
        }
        center.pauseCommand.addTarget { _ in
            Task { @MainActor in
                if let external = Self.externalPlaybackOwner { return external.remotePause() }
                Self.activePlaybackOwner?.pause()
            }
            return .success
        }
        center.stopCommand.addTarget(handler: stopHandler)
        center.togglePlayPauseCommand.addTarget { _ in
            Task { @MainActor in
                if let external = Self.externalPlaybackOwner {
                    return external.isRemotePaused ? external.remotePlay() : external.remotePause()
                }
                guard let owner = Self.activePlaybackOwner else { return }
                if owner.isPaused {
                    owner.resume()
                } else {
                    owner.pause()
                }
            }
            return .success
        }
        center.skipForwardCommand.addTarget { event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? Self.skipInterval
            Task { @MainActor in
                Self.activePlaybackOwner?.skip(by: interval)
            }
            return .success
        }
        center.skipBackwardCommand.addTarget { event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? Self.skipInterval
            Task { @MainActor in
                Self.activePlaybackOwner?.skip(by: -abs(interval))
            }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let position = event.positionTime
            Task { @MainActor in
                guard let owner = Self.activePlaybackOwner,
                      let time = AudioPlaybackSeek.clampedTime(position, duration: owner.duration) else {
                    return
                }
                owner.seek(to: time)
            }
            return .success
        }
    }
}
