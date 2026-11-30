import SwiftUI

/// What the Live Activity card says and how it looks: one card per server for all its agents,
/// "◐ 3 working  ⚠ 1 needs you", what has waited longest, and a timer the phone counts.
/// Shared by the widget extension and the app.
enum LiveActivityPresentation {
    /// "3 working".
    static func running(_ count: Int) -> String {
        String(localized: "\(count) working")
    }

    /// "1 needs you" or "2 need you".
    static func needsYou(_ count: Int) -> String {
        count == 1 ? String(localized: "1 needs you") : String(localized: "\(count) need you")
    }

    /// "All done · 3 finished", or "All done" when the count is not known.
    static func done(finished: Int?) -> String {
        guard let finished, finished > 0 else { return String(localized: "All done") }
        return String(localized: "All done · \(finished) finished")
    }

    /// "3 working · 1 needs you", "All done · 3 finished".
    static func summary(_ state: OppiActivityAttributes.ContentState) -> String {
        if state.isDone { return done(finished: state.finished) }
        var parts: [String] = []
        if state.running > 0 { parts.append(running(state.running)) }
        if state.needsYou > 0 { parts.append(needsYou(state.needsYou)) }
        return parts.joined(separator: " · ")
    }

    /// The top line as one sentence: "Release notes: Ship the draft tonight?", or the fixed
    /// words when a lock hides the session.
    static func line(_ line: LiveActivityTopLine) -> String {
        switch (line.name, line.message) {
        case let (name?, message?): "\(name): \(message)"
        case let (name?, nil): "\(name): \(line.fixed)"
        case let (nil, message?): message
        case (nil, nil): line.fixed
        }
    }

    /// VoiceOver reads the card as one sentence.
    static func spoken(_ state: OppiActivityAttributes.ContentState, line topLine: LiveActivityTopLine?) -> String {
        let counts = "Oppi, \(summary(state))"
        guard let topLine else { return counts }
        return "\(counts). \(line(topLine))"
    }

    /// Waiting on the person leads: orange while anything needs you.
    static func color(_ state: OppiActivityAttributes.ContentState) -> Color {
        if state.needsYou > 0 { return needsYouColor }
        if state.running > 0 { return runningColor }
        return doneColor
    }

    static let runningColor = Color(red: 0.48, green: 0.64, blue: 0.97)
    static let needsYouColor = Color(red: 0.98, green: 0.52, blue: 0.18)
    static let doneColor = Color(red: 0.35, green: 0.86, blue: 0.62)

    static let runningSymbol = "circle.lefthalf.filled"
    static let needsYouSymbol = "exclamationmark.triangle.fill"
    static let doneSymbol = "checkmark.circle.fill"
}

/// The app icon's pixel pi as a logo mark, drawn without a container (HIG: logo marks in a
/// Live Activity go without a container, never the whole icon). The mark takes the state
/// color; the icon's two orange spark cells stay lit only while agents run. Drawn from
/// shapes, not an image, so the Live Activity asset-size limit never applies.
struct LiveActivityPiMark: View {
    let state: OppiActivityAttributes.ContentState
    let size: CGFloat

    var body: some View {
        let showsSparks = state.needsYou == 0 && state.running > 0
        ZStack {
            PixelCells(cells: showsSparks ? Self.body : Self.body + Self.sparks, columns: 6, rows: 6)
                .fill(LiveActivityPresentation.color(state))
            if showsSparks {
                PixelCells(cells: [Self.sparks[0]], columns: 6, rows: 6).fill(Self.sparkAmber)
                PixelCells(cells: [Self.sparks[1]], columns: 6, rows: 6).fill(Self.sparkRed)
            }
        }
        .frame(width: size, height: size)
    }

    // 6x6 grid (column, row) from AppIcon.icon: Assets/5-sparks.svg holds the spark cells;
    // 3-pi-mono.svg and 4-warm-detail.svg hold the rest of the pi.
    private static let sparks: [(Int, Int)] = [(0, 0), (1, 0)]
    private static let body: [(Int, Int)] = [
        (2, 0), (3, 0), (4, 0), (5, 0),
        (1, 1), (1, 2), (1, 3), (1, 4), (1, 5),
        (4, 1), (4, 2), (4, 3), (4, 4), (4, 5), (5, 5),
    ]
    private static let sparkAmber = Color(red: 0.96, green: 0.63, blue: 0.17)
    private static let sparkRed = Color(red: 0.94, green: 0.35, blue: 0.18)
}

/// Rounded square cells on a grid, matching the app icon's cell size and corner ratio.
private struct PixelCells: Shape {
    let cells: [(Int, Int)]
    let columns: Int
    let rows: Int

    func path(in rect: CGRect) -> Path {
        let pitch = min(rect.width / CGFloat(columns), rect.height / CGFloat(rows))
        let side = pitch * 0.88
        let inset = (pitch - side) / 2
        var path = Path()
        for (column, row) in cells {
            path.addRoundedRect(
                in: CGRect(
                    x: rect.minX + CGFloat(column) * pitch + inset,
                    y: rect.minY + CGFloat(row) * pitch + inset,
                    width: side,
                    height: side
                ),
                cornerSize: CGSize(width: side * 0.27, height: side * 0.27),
                style: .continuous
            )
        }
        return path
    }
}
