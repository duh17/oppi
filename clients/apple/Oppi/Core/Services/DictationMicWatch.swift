import Foundation
import Synchronization

/// Reports a dictation microphone that opens while no take is running
/// (`app.dictation_mic_outside_take`): the mic opens only for a take a person started.
///
/// Dictation captures report each open and close, the voice manager reports its takes,
/// and prewarm, model loads and the Voice settings page report while
/// they run, so an open outside a take names what was running when it opened. The
/// event goes out when that mic closes, with `open_ms`, or without it when the app
/// leaves the foreground with the mic still open.
final class DictationMicWatch: Sendable {
    typealias Opener = TelemetryTag.Opener

    static let shared = DictationMicWatch()

    /// A capture's open, to hand back when it closes.
    struct Open: Sendable {
        fileprivate let id: Int
    }

    private struct OutsideTake {
        let opener: Opener
        let voiceEngine: TelemetryTag.VoiceEngine
        let openedAt: ContinuousClock.Instant
    }

    private struct State {
        var activeTakes = 0
        var activities: [Opener: Int] = [:]
        var nextID = 0
        var outsideTakes: [Int: OutsideTake] = [:]
    }

    /// Most specific first: a model load runs inside a prewarm.
    private static let activityOrder: [Opener] = [.modelLoad, .prewarm, .settingsPreview]

    private let state = Mutex(State())

    /// A voice manager's take started (`was` false, `is` true) or ended (the reverse).
    func take(was: Bool, is running: Bool) {
        guard was != running else { return }
        state.withLock { $0.activeTakes = max(0, $0.activeTakes + (running ? 1 : -1)) }
    }

    func begin(_ activity: Opener) {
        state.withLock { $0.activities[activity, default: 0] += 1 }
    }

    func end(_ activity: Opener) {
        state.withLock { state in
            let count = (state.activities[activity] ?? 0) - 1
            state.activities[activity] = count > 0 ? count : nil
        }
    }

    /// A dictation capture started. `fallback` names the opener when nothing reported is
    /// running: the capture's own path (`ready_at_mic` for a Cohere take) or `unknown`.
    func micOpened(voiceEngine: TelemetryTag.VoiceEngine, fallback: Opener) -> Open? {
        state.withLock { state in
            guard state.activeTakes == 0 else { return nil }
            let opener = Self.activityOrder.first { state.activities[$0] != nil } ?? fallback
            state.nextID += 1
            state.outsideTakes[state.nextID] = OutsideTake(
                opener: opener,
                voiceEngine: voiceEngine,
                openedAt: .now
            )
            return Open(id: state.nextID)
        }
    }

    func micClosed(_ open: Open?) {
        guard let open, let outside = state.withLock({ $0.outsideTakes.removeValue(forKey: open.id) }) else {
            return
        }
        Self.report(outside, openMs: Double(outside.openedAt.elapsedMs()))
    }

    /// The app is leaving the foreground: report the mics still open outside a take.
    func reportStillOpen() {
        let open = state.withLock { state in
            defer { state.outsideTakes.removeAll() }
            return Array(state.outsideTakes.values)
        }
        for outside in open {
            Self.report(outside, openMs: nil)
        }
    }

    private static func report(_ outside: OutsideTake, openMs: Double?) {
        Telemetry.record(
            AppDictationMicOutsideTake(
                openMs: openMs,
                voiceEngine: outside.voiceEngine,
                opener: outside.opener
            )
        )
    }
}
