import UIKit

/// A tool's icon from the SF Symbol name its producer gives (`ToolDisplay.icon`, a phone tool's `symbol`, or an
/// inspection glyph). The app draws its hand-drawn Sketch art (`tool-*` symbols in Assets) for the symbols that set
/// covers and the SF Symbol itself for any other. Keyed by symbol, never by tool name.
enum ToolIcon {
    private static let sketches: [String: String] = [
        "calendar": "tool-calendar-read",
        "calendar.badge.plus": "tool-calendar-add",
        "person.2": "tool-subagent",
        "questionmark.bubble": "tool-ask",
        "gearshape.2": "tool-background-job",
        "function": "tool-script",
        "globe": "tool-web",
        "doc.text": "tool-files",
        "puzzlepiece": "tool-mcp",
        "iphone.slash": "tool-phone-offline",
    ]

    /// The icon for `symbol` with `configuration`, as an SF Symbol takes it; nil for a name that is no symbol.
    static func image(_ symbol: String, configuration: UIImage.SymbolConfiguration) -> UIImage? {
        if let sketch = sketches[symbol] {
            return UIImage(named: sketch, in: nil, with: configuration)
        }
        return UIImage(systemName: symbol, withConfiguration: configuration)
    }
}
