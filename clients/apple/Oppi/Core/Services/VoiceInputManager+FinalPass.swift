import Foundation

/// Visual lifecycle of a dictation final-pass diff transition in the composer.
enum DictationFinalPassPhase: Equatable, Sendable {
    /// 0–500 ms: full green tint + underline and full-opacity red struck-through overlay.
    case landing
    /// 500–1000 ms: tint fading, struck-through overlay shrinking and fading out.
    case settling
    /// Reduce Motion (0–600 ms): existing correction underline on changed words, no fade/shrink.
    case reduceMotionHighlight
    /// >= 1000 ms (or after snap / Reduce Motion 600 ms): clean final text; notice visible if words changed.
    case settled
}

/// Active final-pass diff state for the composer that ran a dictation take.
struct VoiceFinalPassState: Equatable, Sendable {
    let take: VoiceCaptureTakeIdentity
    let source: String
    /// Text already in the composer before this take started.
    let textPrefix: String
    let diff: DictationFinalPassDiff
    var phase: DictationFinalPassPhase
    let takeTelemetry: VoiceTakeTelemetry?
    var didAnnounce: Bool = false

    var liveFullText: String { textPrefix + diff.liveText }
    var finalFullText: String { textPrefix + diff.finalText }

    var showsNotice: Bool {
        phase == .settled && diff.showsNotice
    }

    var isAnimating: Bool {
        switch phase {
        case .landing, .settling, .reduceMotionHighlight: true
        case .settled: false
        }
    }
}

extension VoiceInputManager {
    static let finalPassLandingDuration: Duration = .milliseconds(500)
    static let finalPassSettleDuration: Duration = .milliseconds(500)

    /// Immediately snaps any in-flight final-pass settle animation to clean final text.
    /// Keeps the post-settle notice if words changed (until next edit, send, or undo).
    func snapFinalPass() {
        guard let current = finalPass, current.isAnimating else { return }
        finalPassTask?.cancel()
        finalPassTask = nil
        settleFinalPass(for: current.take)
    }

    /// Dismisses both the final-pass animation and its notice (on edit, send, or new take).
    func clearFinalPass() {
        finalPassTask?.cancel()
        finalPassTask = nil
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
        let reduceMotion = !noticeEnvironment.playsMotionMoments()
        let initialPhase: DictationFinalPassPhase = reduceMotion ? .reduceMotionHighlight : .landing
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
            if reduceMotion {
                do {
                    try await environment.sleep(Self.correctionHighlightDuration)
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
