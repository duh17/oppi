import Foundation

/// A count of the time since running work started, as the app shows it while it runs: a panel's
/// `elapsed` node and a plugin page's running item (`since`). Whole seconds, never negative; a
/// start in the future reads as zero. The caller advances it, once a second, while it is visible.
enum ElapsedCount {
    /// The start an epoch-milliseconds `since` names.
    static func start(epochMilliseconds since: Double) -> Date {
        Date(timeIntervalSince1970: since / 1000)
    }

    /// The count at `now`: `clock` reads 0:42 or 1:05:10, `short` reads 42s, 5m, or 1h 5m.
    static func text(since start: Date, at now: Date, short: Bool = false) -> String {
        let total = seconds(since: start, at: now)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if short {
            if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
            return minutes > 0 ? "\(minutes)m" : "\(seconds)s"
        }
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// The same count in words, for the value VoiceOver reads when the element is focused.
    static func spokenText(since start: Date, at now: Date) -> String {
        let total = seconds(since: start, at: now)
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = total >= 3600 ? [.hour, .minute] : (total >= 60 ? [.minute, .second] : [.second])
        formatter.zeroFormattingBehavior = .dropAll
        return formatter.string(from: TimeInterval(total)) ?? ""
    }

    private static func seconds(since start: Date, at now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(start).rounded(.down)))
    }
}
