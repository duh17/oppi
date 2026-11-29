import UIKit

/// A custom event's status mark and its colour, from the `accent` the event states in
/// the protocol (`success`, `warning`, `error`, or none). The card Full draws
/// (`CustomTimelineRowContent`) and the chat style's line (`QuietCardTimelineRowContent`)
/// both read it, so an event carries the same mark whichever row draws it.
enum TraceEventCardChrome {
    static func symbolName(for accent: String?) -> String {
        switch accent {
        case "success": "checkmark.circle.fill"
        case "warning": "exclamationmark.triangle.fill"
        case "error": "xmark.circle.fill"
        default: "info.circle.fill"
        }
    }

    static func color(for accent: String?, palette: ThemePalette) -> UIColor {
        switch accent {
        case "success": palette.ui.green
        case "warning": palette.ui.orange
        case "error": palette.ui.red
        default: palette.ui.blue
        }
    }
}
