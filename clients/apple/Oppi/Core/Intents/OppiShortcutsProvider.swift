import AppIntents

/// Registers Oppi's App Shortcuts with the system.
///
/// These appear automatically in:
/// - Spotlight search (type "Start session in Oppi")
/// - Siri ("Hey Siri, start a session in Oppi")
/// - Shortcuts app (as pre-configured actions)
/// - Action Button set to a Shortcut
///
/// Xcode reads each `systemImageName` at build time and takes only a literal, so the names are spelled here;
/// `AppIntentsIconTests` holds each to its `IconRole` in the built metadata.
struct OppiShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        // One tap or phrase to talk to Pi. The Agent phrases below name who answers; to
        // choose the workspace too, add the New Session action to a Shortcut.
        AppShortcut(
            intent: StartQuickSessionIntent(mode: .liveVoice),
            phrases: [
                "Talk to \(.applicationName)",
                "Call \(.applicationName)",
                "Start Live Voice in \(.applicationName)",
            ],
            shortTitle: "Live Voice",
            systemImageName: "waveform"
        )

        // A saved Agent by name. "Talk to" and "Call" start a Live Voice call, as they do
        // without one; the others open the composer. The workspace is Quick Session's pick
        // for that Agent. The names come from `AgentEntityQuery`, which
        // `AgentShortcutPhrases` keeps current.
        AppShortcut(
            intent: StartQuickSessionIntent(mode: .liveVoice),
            phrases: [
                "Talk to \(\.$agent) in \(.applicationName)",
                "Call \(\.$agent) in \(.applicationName)",
            ],
            shortTitle: "Talk to Agent",
            systemImageName: "waveform"
        )

        AppShortcut(
            intent: StartQuickSessionIntent(mode: .message),
            phrases: [
                "New \(\.$agent) session in \(.applicationName)",
                "Open \(\.$agent) in \(.applicationName)",
            ],
            shortTitle: "New Agent Session",
            systemImageName: "person.crop.circle.badge.plus"
        )

        // One tile per mode: Message, Dictation, Live Voice.
        AppShortcut(
            intent: StartQuickSessionIntent(),
            phrases: [
                "New \(\.$mode) in \(.applicationName)",
                "Open \(.applicationName) in \(\.$mode)",
            ],
            shortTitle: "New Session",
            systemImageName: "plus.message"
        )

        AppShortcut(
            intent: StartOppiSessionIntent(),
            phrases: [
                "Start a session in \(.applicationName)",
                "Open a session in \(.applicationName)",
                "New session in \(.applicationName)",
                "Start a session in \(.applicationName) in \(\.$workspace)",
                "Open a session in \(.applicationName) in \(\.$workspace)",
                "New session in \(.applicationName) in \(\.$workspace)",
            ],
            shortTitle: "Start Session",
            systemImageName: "plus.message"
        )

        AppShortcut(
            intent: AskOppiIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Send to \(.applicationName)",
                "Tell \(.applicationName)",
            ],
            shortTitle: "Ask Pi",
            systemImageName: "paperplane"
        )
    }
}
