import Foundation
import DictationCore

/// Active final-pass diff state for the composer that ran a dictation take.
struct VoiceFinalPassState: Equatable, Sendable {
    let take: VoiceCaptureTakeIdentity
    let source: String
    /// Text already in the composer before this take started.
    let textPrefix: String
    let diff: DictationFinalPassDiff
    /// The composer's marks: the whole final text, computed once when the pass is published.
    let marks: DictationFinalPassDiff.Marks
    var phase: DictationCorrectionPhase
    let takeTelemetry: VoiceTakeTelemetry?
    var didAnnounce: Bool
    let landedAt: ContinuousClock.Instant

    init(
        take: VoiceCaptureTakeIdentity,
        source: String,
        textPrefix: String,
        diff: DictationFinalPassDiff,
        phase: DictationCorrectionPhase,
        takeTelemetry: VoiceTakeTelemetry?,
        didAnnounce: Bool = false,
        landedAt: ContinuousClock.Instant = .now,
        marks: DictationFinalPassDiff.Marks? = nil
    ) {
        self.take = take
        self.source = source
        self.textPrefix = textPrefix
        self.diff = diff
        self.marks = marks ?? diff.marks()
        self.phase = phase
        self.takeTelemetry = takeTelemetry
        self.didAnnounce = didAnnounce
        self.landedAt = landedAt
    }

    func correctionPhase(at now: ContinuousClock.Instant, reduceMotion: Bool) -> DictationCorrectionPhase {
        DictationCorrection(
            kind: .finalPass,
            startUTF16: 0,
            diff: diff,
            marks: marks,
            landedAt: landedAt
        ).phase(at: now, reduceMotion: reduceMotion)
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
    var phase: DictationCorrectionPhase
    let landedAt: ContinuousClock.Instant

    init(
        take: VoiceCaptureTakeIdentity,
        source: String,
        textPrefix: String,
        startUTF16: Int,
        diff: DictationFinalPassDiff,
        phase: DictationCorrectionPhase,
        landedAt: ContinuousClock.Instant = .now,
        marks: DictationFinalPassDiff.Marks? = nil
    ) {
        self.take = take
        self.source = source
        self.textPrefix = textPrefix
        self.startUTF16 = startUTF16
        self.diff = diff
        self.marks = marks ?? diff.marks()
        self.phase = phase
        self.landedAt = landedAt
    }

    func correctionPhase(at now: ContinuousClock.Instant, reduceMotion: Bool) -> DictationCorrectionPhase {
        DictationCorrection(
            kind: .pausePass,
            startUTF16: startUTF16,
            diff: diff,
            marks: marks,
            landedAt: landedAt
        ).phase(at: now, reduceMotion: reduceMotion)
    }

    var isAnimating: Bool {
        switch phase {
        case .landing, .settling, .still: true
        case .settled: false
        }
    }
}

extension VoiceInputManager {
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
    func publishPausePass(_ revision: DictationRevision) {
        guard state == .recording, takeDraftLook == .wholeTakeSecondary,
              let take = currentCaptureTakeIdentity(), let source = activeRecordingSource else { return }
        wholeTakeDraftSettledPrefixUTF16 = revision.settledPrefixUTF16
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
        let startUTF16 = revision.startUTF16
        let environment = noticeEnvironment
        let still = !environment.playsMotionMoments()
        let landedAt = environment.now()
        let marks = diff.marks()
        let initialPhase = DictationCorrection(
            kind: .pausePass,
            startUTF16: startUTF16,
            diff: diff,
            marks: marks,
            landedAt: landedAt
        ).phase(at: landedAt, reduceMotion: still)
        pausePass = VoicePausePassState(
            take: take,
            source: source,
            textPrefix: activeTakeTextPrefix,
            startUTF16: startUTF16,
            diff: diff,
            phase: initialPhase,
            landedAt: landedAt,
            marks: marks
        )
        markTranscriptPresentationChanged()

        pausePassTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let current = self.pausePass, current.take == take else { return }
                switch current.correctionPhase(at: environment.now(), reduceMotion: still) {
                case .landing:
                    do {
                        try await environment.sleep(DictationCorrection.landingDuration)
                    } catch {
                        return
                    }
                case .settling:
                    var settling = current
                    settling.phase = .settling
                    self.pausePass = settling
                    self.markTranscriptPresentationChanged()
                    do {
                        try await environment.sleep(DictationCorrection.settlingDuration)
                    } catch {
                        return
                    }
                case .still:
                    do {
                        try await environment.sleep(DictationCorrection.stillDuration)
                    } catch {
                        return
                    }
                case .settled:
                    self.pausePassTask = nil
                    self.pausePass = nil
                    self.markTranscriptPresentationChanged()
                    return
                }
            }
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
        let environment = noticeEnvironment
        let still = !environment.playsMotionMoments()
        let landedAt = environment.now()
        let marks = diff.marks()
        let initialPhase = DictationCorrection(
            kind: .finalPass,
            startUTF16: 0,
            diff: diff,
            marks: marks,
            landedAt: landedAt
        ).phase(at: landedAt, reduceMotion: still)
        finalPass = VoiceFinalPassState(
            take: take,
            source: source,
            textPrefix: textPrefix,
            diff: diff,
            phase: initialPhase,
            takeTelemetry: takeTelemetry,
            landedAt: landedAt,
            marks: marks
        )
        markTranscriptPresentationChanged()

        finalPassTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let current = self.finalPass, current.take == take else { return }
                switch current.correctionPhase(at: environment.now(), reduceMotion: still) {
                case .landing:
                    do {
                        try await environment.sleep(DictationCorrection.landingDuration)
                    } catch {
                        return
                    }
                case .settling:
                    var settling = current
                    settling.phase = .settling
                    self.finalPass = settling
                    self.markTranscriptPresentationChanged()
                    do {
                        try await environment.sleep(DictationCorrection.settlingDuration)
                    } catch {
                        return
                    }
                case .still:
                    do {
                        try await environment.sleep(DictationCorrection.stillDuration)
                    } catch {
                        return
                    }
                case .settled:
                    self.settleFinalPass(for: take)
                    return
                }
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
        phase: DictationCorrectionPhase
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
