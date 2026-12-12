import Foundation

/// Visual lifecycle of a dictation final-pass diff transition in the composer.
enum DictationFinalPassPhase: Equatable, Sendable {
    /// 0–500 ms: full green tint + underline and full-opacity red struck-through overlay.
    case landing
    /// 500–1000 ms: tint fading, struck-through overlay shrinking and fading out.
    case settling
    /// Motion off (`MotionPolicy`), 0–1000 ms: the landing's green tint and underline on
    /// changed words, held still; no removed-word overlay and no fade.
    case still
    /// >= 1000 ms (or after snap): clean final text; notice visible if words changed.
    case settled
}

/// Active final-pass diff state for the composer that ran a dictation take.
struct VoiceFinalPassState: Equatable, Sendable {
    let take: VoiceCaptureTakeIdentity
    let source: String
    /// Text already in the composer before this take started.
    let textPrefix: String
    let diff: DictationFinalPassDiff
    /// The composer's marks: the whole final text, computed once when the pass is published.
    let marks: DictationFinalPassDiff.Marks
    var phase: DictationFinalPassPhase
    let takeTelemetry: VoiceTakeTelemetry?
    var didAnnounce: Bool

    init(
        take: VoiceCaptureTakeIdentity,
        source: String,
        textPrefix: String,
        diff: DictationFinalPassDiff,
        phase: DictationFinalPassPhase,
        takeTelemetry: VoiceTakeTelemetry?,
        didAnnounce: Bool = false
    ) {
        self.take = take
        self.source = source
        self.textPrefix = textPrefix
        self.diff = diff
        marks = diff.marks()
        self.phase = phase
        self.takeTelemetry = takeTelemetry
        self.didAnnounce = didAnnounce
    }

    var liveFullText: String { textPrefix + diff.liveText }
    var finalFullText: String { textPrefix + diff.finalText }

    var showsNotice: Bool {
        phase == .settled && diff.showsNotice
    }

    var isAnimating: Bool {
        switch phase {
        case .landing, .settling, .still: true
        case .settled: false
        }
    }
}

/// A pause pass's change animation for one finished Cohere segment. The segment's
/// revised words use the final pass's marks; the rest of the take keeps its draft look.
struct VoicePausePassState: Equatable, Sendable {
    let take: VoiceCaptureTakeIdentity
    let source: String
    /// Text already in the composer before this take started.
    let textPrefix: String
    /// UTF-16 offset in the take's own text where the revised segment starts.
    let startUTF16: Int
    let diff: DictationFinalPassDiff
    let marks: DictationFinalPassDiff.Marks
    var phase: DictationFinalPassPhase

    init(
        take: VoiceCaptureTakeIdentity,
        source: String,
        textPrefix: String,
        startUTF16: Int,
        diff: DictationFinalPassDiff,
        phase: DictationFinalPassPhase
    ) {
        self.take = take
        self.source = source
        self.textPrefix = textPrefix
        self.startUTF16 = startUTF16
        self.diff = diff
        marks = diff.marks()
        self.phase = phase
    }

    var isAnimating: Bool {
        switch phase {
        case .landing, .settling, .still: true
        case .settled: false
        }
    }
}

extension VoiceInputManager {
    static let finalPassLandingDuration: Duration = .milliseconds(500)
    static let finalPassSettleDuration: Duration = .milliseconds(500)
    /// Motion off shows the changed words as long as landing and settling together.
    static let finalPassStillDuration: Duration = .milliseconds(1000)

    /// Cancels the pause pass's change animation: a new take, an edit, send, or teardown.
    /// Stop ends it with the take, whose text is no longer recording.
    func clearPausePass() {
        pausePassTask?.cancel()
        pausePassTask = nil
        guard pausePass != nil else { return }
        pausePass = nil
        markTranscriptPresentationChanged()
    }

    /// Publishes a pause pass's revised segment at the final pass's landing phase, then
    /// settles it like the final pass (still under Motion off). The take's text is already
    /// the revised text when this runs.
    func publishPausePass(_ revision: VoicePausePassRevision) {
        guard state == .recording, takeDraftLook == .wholeTakeSecondary,
              let take = currentCaptureTakeIdentity(), let source = activeRecordingSource else { return }
        wholeTakeDraftSettledPrefixLength = revision.settledPrefixLength
        pausePassTask?.cancel()
        pausePassTask = nil
        guard let diff = DictationFinalPassDiff.compute(
            live: revision.liveText,
            final: revision.revisedText
        ) else {
            pausePass = nil
            markTranscriptPresentationChanged()
            return
        }
        let prefix = String(finalizedTranscript.prefix(max(0, revision.startOffset)))
        let startUTF16 = (prefix as NSString).length
        let still = !noticeEnvironment.playsMotionMoments()
        pausePass = VoicePausePassState(
            take: take,
            source: source,
            textPrefix: activeTakeTextPrefix,
            startUTF16: startUTF16,
            diff: diff,
            phase: still ? .still : .landing
        )
        markTranscriptPresentationChanged()

        let environment = noticeEnvironment
        pausePassTask = Task { @MainActor [weak self] in
            do {
                try await environment.sleep(still ? Self.finalPassStillDuration : Self.finalPassLandingDuration)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.pausePass?.take == take else { return }
            if !still, var current = self.pausePass, current.phase == .landing {
                current.phase = .settling
                self.pausePass = current
                self.markTranscriptPresentationChanged()
                do {
                    try await environment.sleep(Self.finalPassSettleDuration)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.pausePass?.take == take else { return }
            }
            self.pausePassTask = nil
            self.pausePass = nil
            self.markTranscriptPresentationChanged()
        }
    }

    /// Immediately snaps any in-flight final-pass settle animation to clean final text.
    /// Keeps the post-settle notice if words changed (until next edit, send, or undo).
    func snapFinalPass() {
        guard let current = finalPass, current.isAnimating else { return }
        finalPassTask?.cancel()
        finalPassTask = nil
        settleFinalPass(for: current.take)
    }

    /// Dismisses both the final-pass animation and its notice, and the pause pass's
    /// changed-words animation (on edit, send, undo, or new take).
    func clearFinalPass() {
        finalPassTask?.cancel()
        finalPassTask = nil
        clearPausePass()
        guard finalPass != nil else { return }
        finalPass = nil
        markTranscriptPresentationChanged()
    }

    /// Restores the live text by consuming the active final-pass state and recording
    /// `app.dictation_final_pass_undone`. Returns the full composer text to restore.
    @discardableResult
    func undoFinalPass() -> String? {
        guard let current = finalPass else { return nil }
        let liveFullText = current.liveFullText
        let changedWords = current.diff.changedWordCount
        let takeTelemetry = current.takeTelemetry
        clearFinalPass()
        if let takeTelemetry {
            Telemetry.record(
                takeTelemetry.finalPassUndoneEvent(changedWords: changedWords),
                sessionId: activeSessionId
            )
        }
        return liveFullText
    }

    func publishFinalPass(
        take: VoiceCaptureTakeIdentity,
        source: String,
        textPrefix: String,
        diff: DictationFinalPassDiff,
        takeTelemetry: VoiceTakeTelemetry?
    ) {
        finalPassTask?.cancel()
        finalPassTask = nil
        let still = !noticeEnvironment.playsMotionMoments()
        let initialPhase: DictationFinalPassPhase = still ? .still : .landing
        finalPass = VoiceFinalPassState(
            take: take,
            source: source,
            textPrefix: textPrefix,
            diff: diff,
            phase: initialPhase,
            takeTelemetry: takeTelemetry
        )
        markTranscriptPresentationChanged()

        let environment = noticeEnvironment
        finalPassTask = Task { @MainActor [weak self] in
            if still {
                do {
                    try await environment.sleep(Self.finalPassStillDuration)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.finalPass?.take == take else { return }
                self.settleFinalPass(for: take)
            } else {
                do {
                    try await environment.sleep(Self.finalPassLandingDuration)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.finalPass?.take == take else { return }
                if var current = self.finalPass, current.phase == .landing {
                    current.phase = .settling
                    self.finalPass = current
                    self.markTranscriptPresentationChanged()
                }
                do {
                    try await environment.sleep(Self.finalPassSettleDuration)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.finalPass?.take == take else { return }
                self.settleFinalPass(for: take)
            }
        }
    }

    func settleFinalPass(for take: VoiceCaptureTakeIdentity) {
        finalPassTask = nil
        guard var current = finalPass, current.take == take else { return }
        if current.diff.showsNotice {
            current.phase = .settled
            let shouldAnnounce = !current.didAnnounce
            current.didAnnounce = true
            finalPass = current
            if shouldAnnounce {
                noticeEnvironment.announce(current.diff.noticeSummary)
            }
        } else {
            finalPass = nil
        }
        markTranscriptPresentationChanged()
    }

    #if DEBUG
    /// Publishes a final-pass diff at a fixed phase for design-review previews.
    func debugPublishFinalPass(
        owner: String,
        textPrefix: String = "",
        liveText: String,
        finalText: String,
        phase: DictationFinalPassPhase
    ) {
        finalPassTask?.cancel()
        finalPassTask = nil
        guard let diff = DictationFinalPassDiff.compute(live: liveText, final: finalText) else {
            finalPass = nil
            markTranscriptPresentationChanged()
            return
        }
        let take = VoiceCaptureTakeIdentity(
            requestID: nextStartRequestID + 1,
            composerGeneration: composerGeneration
        )
        finalPass = VoiceFinalPassState(
            take: take,
            source: owner,
            textPrefix: textPrefix,
            diff: diff,
            phase: phase,
            takeTelemetry: nil,
            didAnnounce: phase == .settled
        )
        markTranscriptPresentationChanged()
    }
    #endif
}
