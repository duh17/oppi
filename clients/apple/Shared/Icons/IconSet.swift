/// The app's one icon set: its hand-drawn Sketch symbols (`tool-*` in `Icons.xcassets`, which the app and each extension that compiles this file ship) laid over Apple's SF Symbols.
///
/// Keyed by SF Symbol name, never by tool or plugin name, so a role and a server-sent name for the same symbol
/// (`ToolDisplay.icon`, a phone tool) draw the same art; a symbol the table does not name draws as itself.
/// Swapping one icon, or the whole set, is an edit here. A symbol drawn with a layered effect (variable colour,
/// palette, draw-on) keeps Apple's art: the Sketch symbols have one layer. `IconRegistryTests` holds the roles
/// drawn with an effect and fails when one gains an override.
enum IconSet {
    static let overrides: [String: String] = [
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
}
