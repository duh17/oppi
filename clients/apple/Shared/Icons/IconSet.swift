/// The app's icon sets: its hand-drawn Sketch symbols (`sketch-*` in `Icons.xcassets`, which the app and each
/// extension that compiles this file ship) laid over Apple's SF Symbols.
///
/// Keyed by SF Symbol name, never by tool or plugin name, so a role and a server-sent name for the same symbol
/// (`ToolDisplay.icon`, a phone tool) draw the same art. Swapping one icon, or a whole set, is an edit here.
/// The Sketch symbols have one layer, so they take only whole-symbol effects (pulse, bounce, wiggle).
enum IconSet {
    /// The drawings the whole app shows: a symbol this table does not name draws as itself.
    static let overrides: [String: String] = [
        "calendar": "sketch-calendar-read",
        "calendar.badge.plus": "sketch-calendar-add",
        "person.2": "sketch-subagent",
        "questionmark.bubble": "sketch-ask",
        "gearshape.2": "sketch-background-job",
        "function": "sketch-script",
        "globe": "sketch-web",
        "doc.text": "sketch-files",
        "puzzlepiece": "sketch-mcp",
        "iphone.slash": "sketch-phone-offline",
    ]

    /// The chat's set (`Icons.chatImage`): every icon a chat shows is hand-drawn, so a symbol this table does not
    /// name draws `chatFallback`, never Apple's art. The rest of the app keeps Apple's art for these names.
    static let chat: [String: String] = overrides.merging([
        // Tool rows and their language badges
        "questionmark": "sketch-interactive",
        "speaker.wave.2.fill": "sketch-audio",
        "photo": "sketch-media",
        "photo.fill": "sketch-media",
        "dollarsign": "sketch-shell",
        "arrow.left.arrow.right": "sketch-diff",
        "pencil": "sketch-write",
        "magnifyingglass": "sketch-read",
        "terminal": "sketch-terminal",
        "apple.terminal": "sketch-terminal",
        "cylinder": "sketch-database",
        "waveform": "sketch-waveform",
        "video.fill": "sketch-video",
        "chevron.left.forwardslash.chevron.right": "sketch-code",
        "sparkle": "sketch-sparkle",
        // Call, card and session status
        "play.circle.fill": "sketch-status-running",
        "checkmark.circle.fill": "sketch-status-done",
        "xmark.circle.fill": "sketch-status-failed",
        "exclamationmark.circle.fill": "sketch-status-interrupted",
        "minus.circle.fill": "sketch-status-skipped",
        "exclamationmark.triangle.fill": "sketch-status-warning",
        "info.circle.fill": "sketch-status-info",
        "arrow.triangle.2.circlepath": "sketch-compact",
        "arrow.clockwise.circle": "sketch-compact",
        "arrow.triangle.branch": "sketch-branch",
        "checkmark": "sketch-status-check",
        "hand.raised.fill": "sketch-hand",
        "hand.raised.circle.fill": "sketch-hand",
        "questionmark.bubble.fill": "sketch-ask",
        "questionmark.circle.fill": "sketch-ask",
        "lock.fill": "sketch-lock",
        "lock.circle.fill": "sketch-lock",
        "circle.fill": "sketch-status-idle",
        "stop.fill": "sketch-status-stopped",
        // Jobs drawer rows: queued and not started
        "clock": "sketch-queue",
        "ellipsis.circle": "sketch-status-skipped",
        // Composer pills and notice chips
        "text.append": "sketch-queue",
        "list.bullet": "sketch-list",
        "tray": "sketch-tray",
        "folder": "sketch-files",
        "bell": "sketch-bell",
    ]) { app, _ in app }

    /// The chat's drawing for any name `chat` lacks, a server's name that is no SF Symbol included: a wrench.
    static let chatFallback = "sketch-tool"
}
