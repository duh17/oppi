/// What an icon means, never what it looks like: the app's icon vocabulary, as `ThemePalette` is its colours.
/// `IconCatalog.swift` names each role's SF Symbol, `IconSet.swift` lays the app's own art over them, and
/// `Icons` resolves both. A call site names a role (`UIImage.icon(.statusDone)`), never a symbol name;
/// `scripts/icon-registry-guard.ts` counts the sites that still do.
///
/// The raw value is the role's stable id, `family.name`. Add a role when a call site needs a meaning the list
/// lacks; two meanings that share a symbol today are still two roles.
enum IconRole: String, CaseIterable, Sendable {
    // MARK: Tools: what a call did, from its facts (`ToolContentDescriptorBuilder.glyph`) or a phone tool

    case toolInteractive = "tool.interactive"
    case toolAudio = "tool.audio"
    case toolMedia = "tool.media"
    case toolShell = "tool.shell"
    case toolDiff = "tool.diff"
    case toolWrite = "tool.write"
    case toolRead = "tool.read"
    case toolScript = "tool.script"
    case toolCalendar = "tool.calendar"
    case toolCalendarAdd = "tool.calendarAdd"

    // MARK: Status: sessions, runs, calls, connections

    case statusRunning = "status.running"
    /// A run, call or check that succeeded.
    case statusDone = "status.done"
    /// A session whose agent finished, in the terminal and toolbar glyph.
    case statusSessionDone = "status.sessionDone"
    /// A step that failed: a notebook cell, a danger tone.
    case statusFailed = "status.failed"
    /// Something that went wrong and wants a look: a session error, a failed scheduled run or server update.
    case statusError = "status.error"
    /// A caution that is not yet an error.
    case statusWarning = "status.warning"
    case statusSkipped = "status.skipped"
    case statusQueued = "status.queued"
    case statusIdle = "status.idle"
    case statusStopped = "status.stopped"
    /// What a session's program asks of the user now, in the terminal and toolbar glyph.
    case statusNeedsApproval = "status.needsApproval"
    case statusQuestion = "status.question"
    case statusSignIn = "status.signIn"
    /// A blocked session in a list (session rows, the thread strip), by what it waits on.
    case statusBlockedOnApproval = "status.blockedOnApproval"
    case statusBlockedOnQuestion = "status.blockedOnQuestion"
    case statusBlockedOnSignIn = "status.blockedOnSignIn"
    case statusConnected = "status.connected"
    case statusConnecting = "status.connecting"
    case statusRecovering = "status.recovering"
    case statusOffline = "status.offline"
    case statusUnpaired = "status.unpaired"

    // MARK: Providers: what a model provider is, and what a row's menu does to it

    /// A custom model endpoint: one the owner pointed Oppi at.
    case providerEndpoint = "provider.endpoint"
    /// Adds a provider or an endpoint.
    case providerAdd = "provider.add"
    case providerEdit = "provider.edit"
    case providerSetKey = "provider.setKey"
    case providerRemoveKey = "provider.removeKey"
    case providerDelete = "provider.delete"
}
