import ActivityKit
import SwiftUI
import WidgetKit

private let changeAnimation = Animation.easeInOut(duration: 0.22)

/// Oppi's Live Activity on the Lock Screen and in the Dynamic Island: one card per server for
/// all its agents. It counts threads (a top-level session with its subagents) that work, that
/// wait on you, and that finished; names what has waited longest; and counts time on the
/// phone, so the server pushes only when something changes. Tapping it opens the session that
/// waits, else the session list.
struct OppiLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: OppiActivityAttributes.self) { context in
            let line = Self.topLine(context.state)
            LockScreenView(state: context.state, line: line, isStale: context.isStale)
                .widgetURL(line?.url ?? LiveActivityTopLine.sessionsURL)
        } dynamicIsland: { context in
            let line = Self.topLine(context.state)
            return DynamicIsland {
                // Insets keep the top row concentric with the island's 44 pt corners;
                // flush against the region edge the mark's top-left cells were clipped.
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        LiveActivityPiMark(state: context.state, size: 22)
                        Text("Oppi")
                            .font(.caption.bold())
                    }
                    .padding(.leading, 10)
                    .padding(.top, 6)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(LiveActivityPresentation.spoken(context.state, line: line))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    CardTimer(state: context.state, isStale: context.isStale)
                        .font(.caption.weight(.semibold))
                        .padding(.trailing, 10)
                        .padding(.top, 6)
                        .accessibilityHidden(true)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        CountsRow(state: context.state)
                        if let line {
                            TopLineText(line: line, lineLimit: 1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                    .accessibilityHidden(true)
                }
            } compactLeading: {
                LiveActivityPiMark(state: context.state, size: 18)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(LiveActivityPresentation.spoken(context.state, line: line))
            } compactTrailing: {
                CompactCounts(state: context.state)
                    .accessibilityHidden(true)
            } minimal: {
                MinimalCount(state: context.state)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(LiveActivityPresentation.spoken(context.state, line: line))
            }
            .widgetURL(line?.url ?? LiveActivityTopLine.sessionsURL)
        }
    }

    /// The top line, opened with this phone's push key and the locks the app last published.
    private static func topLine(_ state: OppiActivityAttributes.ContentState) -> LiveActivityTopLine? {
        LiveActivityTopLine.resolve(
            state,
            key: { PushSharedStore.loadKey(keyId: $0)?.material },
            redaction: { PushSharedStore.loadRedactionSnapshot() }
        )
    }
}

// MARK: - Lock Screen

private struct LockScreenView: View {
    let state: OppiActivityAttributes.ContentState
    let line: LiveActivityTopLine?
    let isStale: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            LiveActivityPiMark(state: state, size: 30)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Oppi")
                        .font(.subheadline.bold())
                    Spacer(minLength: 8)
                    CardTimer(state: state, isStale: isStale)
                        .font(.subheadline.weight(.semibold))
                }
                CountsRow(state: state)
                if let line {
                    TopLineText(line: line, lineLimit: 2)
                }
            }
        }
        .padding(16)
        // Stale: the server has not reached the card for hours; it may have gone quiet.
        .opacity(isStale ? 0.55 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LiveActivityPresentation.spoken(state, line: line))
    }
}

// MARK: - Parts

/// "◐ 3 working  ⚠ 1 needs you", or "✓ All done · 3 finished".
private struct CountsRow: View {
    let state: OppiActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 12) {
            if state.isDone {
                Label(LiveActivityPresentation.done(finished: state.finished), systemImage: LiveActivityPresentation.doneSymbol)
                    .foregroundStyle(LiveActivityPresentation.doneColor)
            } else {
                if state.running > 0 {
                    Label(LiveActivityPresentation.running(state.running), systemImage: LiveActivityPresentation.runningSymbol)
                        .foregroundStyle(LiveActivityPresentation.runningColor)
                }
                if state.needsYou > 0 {
                    Label(LiveActivityPresentation.needsYou(state.needsYou), systemImage: LiveActivityPresentation.needsYouSymbol)
                        .foregroundStyle(LiveActivityPresentation.needsYouColor)
                }
            }
        }
        .labelStyle(CountLabelStyle())
        .font(.caption.weight(.semibold))
        .lineLimit(1)
        .contentTransition(.numericText())
        .animation(changeAnimation, value: state)
    }
}

/// Icon and words a few points apart, the icon a little smaller than the text.
private struct CountLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// What has waited longest: "Release notes: Ship the draft tonight?".
private struct TopLineText: View {
    let line: LiveActivityTopLine
    let lineLimit: Int

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.primary)
            .lineLimit(lineLimit)
            .multilineTextAlignment(.leading)
    }

    /// The session's name in bold, then what it waits on.
    private var text: AttributedString {
        var text = AttributedString(line.message ?? line.fixed)
        if let name = line.name {
            var lead = AttributedString("\(name): ")
            lead.inlinePresentationIntent = .stronglyEmphasized
            text = lead + text
        }
        return text
    }
}

/// How long the longest wait has gone on (orange), or the longest run (secondary). The phone
/// counts it: no push ever moves it. Hidden once all are done, and when the card is stale.
private struct CardTimer: View {
    let state: OppiActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        if let since = state.sinceDate, !state.isDone, !isStale {
            Text(timerInterval: min(since, .now)...Date.distantFuture, countsDown: false)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .foregroundStyle(state.needsYou > 0 ? LiveActivityPresentation.needsYouColor : .secondary)
                // A timer text takes all the width it is offered.
                .frame(maxWidth: 72, alignment: .trailing)
        }
    }
}

/// "◐3 ⚠1", or "✓3" once all are done.
private struct CompactCounts: View {
    let state: OppiActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 5) {
            if state.isDone {
                CompactCount(symbol: LiveActivityPresentation.doneSymbol, value: state.finished, color: LiveActivityPresentation.doneColor)
            } else {
                if state.running > 0 {
                    CompactCount(symbol: LiveActivityPresentation.runningSymbol, value: state.running, color: LiveActivityPresentation.runningColor)
                }
                if state.needsYou > 0 {
                    CompactCount(symbol: LiveActivityPresentation.needsYouSymbol, value: state.needsYou, color: LiveActivityPresentation.needsYouColor)
                }
            }
        }
        .animation(changeAnimation, value: state)
    }
}

/// Minimal shows live data (HIG): what needs you while anything does, else what works.
private struct MinimalCount: View {
    let state: OppiActivityAttributes.ContentState

    var body: some View {
        if state.needsYou > 0 {
            CompactCount(symbol: LiveActivityPresentation.needsYouSymbol, value: state.needsYou, color: LiveActivityPresentation.needsYouColor)
        } else if state.running > 0 {
            CompactCount(symbol: LiveActivityPresentation.runningSymbol, value: state.running, color: LiveActivityPresentation.runningColor)
        } else {
            Image(systemName: LiveActivityPresentation.doneSymbol)
                .foregroundStyle(LiveActivityPresentation.doneColor)
        }
    }
}

private struct CompactCount: View {
    let symbol: String
    let value: Int?
    let color: Color

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: symbol)
                .imageScale(.small)
            if let value {
                Text(value, format: .number)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
        }
        .font(.caption.weight(.bold))
        .foregroundStyle(color)
    }
}
