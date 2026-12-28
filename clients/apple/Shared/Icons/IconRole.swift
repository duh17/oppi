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
    /// A run of tool calls folded into one line in the chat.
    case toolCalls = "tool.calls"

    // MARK: Status: sessions, runs, calls, connections

    /// One thing in progress now: a working session, a scheduled run underway, a live page.
    case statusRunning = "status.running"
    /// How many agents are at work, as one aggregate count (a server's Live Activity).
    case statusAgentsWorking = "status.agentsWorking"
    /// Agents waiting on the person, counted together on a server's Live Activity.
    case statusNeedsYou = "status.needsYou"
    /// A run, call or check that succeeded; every agent finished.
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
    /// A call the session stopped before it finished; an error notice.
    case statusInterrupted = "status.interrupted"
    /// A note that is neither good nor bad news: a system or trace card.
    case statusInfo = "status.info"
    /// The model thinking, in the chat's thinking row.
    case statusThinking = "status.thinking"
    /// Context being compacted, or compacted.
    case statusCompacting = "status.compacting"
    /// A compacted turn being tried again.
    case statusRetrying = "status.retrying"
    /// An extension's notice, in the chip above the composer.
    case statusNotice = "status.notice"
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
    /// Something a lock holds, shown without its name.
    case statusLocked = "status.locked"
    case statusConnected = "status.connected"
    case statusConnecting = "status.connecting"
    case statusRecovering = "status.recovering"
    case statusOffline = "status.offline"
    case statusUnpaired = "status.unpaired"

    // MARK: Providers: what a model provider is, and what a row's menu does to it

    /// Adds a provider.
    case providerAdd = "provider.add"

    // MARK: Actions: what a control, shortcut or menu item starts

    case actionNewSession = "action.newSession"
    case actionNewAgentSession = "action.newAgentSession"
    case actionLiveVoice = "action.liveVoice"
    case actionDictate = "action.dictate"
    /// Ask Pi something from Siri or a Shortcut.
    case actionAsk = "action.ask"
    case actionAdd = "action.add"
    case actionEdit = "action.edit"
    case actionRemove = "action.remove"
    case actionRename = "action.rename"
    /// Putting this device's lock on a chat or a project.
    case actionLock = "action.lock"
    /// Taking it off, and opening what a passcode locks.
    case actionUnlock = "action.unlock"
    case actionSignIn = "action.signIn"
    case actionSignOut = "action.signOut"
    /// Give permission that was withdrawn or never given.
    case actionAllow = "action.allow"
    /// Enter or replace a pasted token.
    case actionEnterToken = "action.enterToken"
    case actionReload = "action.reload"
    /// Opens something of the chat in the full-screen reader.
    case actionFullScreen = "action.fullScreen"
    /// A bar button that opens a menu of the screen's other actions.
    case actionMore = "action.more"
    /// The mark in an answer that is picked.
    case actionPicked = "action.picked"
    /// Every model of a provider is chosen in the model list's Edit mode.
    case actionAllChosen = "action.allChosen"
    /// Some of a provider's models are chosen in the model list's Edit mode.
    case actionSomeChosen = "action.someChosen"
    /// None of a provider's models is chosen in the model list's Edit mode.
    case actionNoneChosen = "action.noneChosen"
    /// Closes a tab, on the tab itself.
    case actionClose = "action.close"
    case actionSearch = "action.search"
    /// Shows a picture or file large.
    case actionViewLarge = "action.viewLarge"
    /// Puts something into a chat's message field.
    case actionSendToChat = "action.sendToChat"
    /// Takes back what was done: an answer that has not left yet, an edit, an archive.
    case actionUndo = "action.undo"
    /// Plays a clip, on its still picture.
    case actionPlay = "action.play"

    // MARK: Navigation: places the app opens to

    /// The Pinned list; the home-screen quick action names it in Info.plist, where `IconRegistryTests` checks it.
    case navPinned = "nav.pinned"

    // MARK: Entities and files

    case entityWorkspace = "entity.workspace"
    case entitySession = "entity.session"
    /// A server's archived places.
    case entityArchive = "entity.archive"
    /// An MCP server the owner added.
    case entityMcpServer = "entity.mcpServer"
    /// A plugin that sent a message and names no icon of its own.
    case entityPlugin = "entity.plugin"
    /// This device's phone tools: the Phone row on MCP Servers.
    case entityPhone = "entity.phone"
    /// The same row on iPad.
    case entityPad = "entity.pad"
    case fileDocument = "file.document"
    case fileImage = "file.image"
    /// A file's kind in a tool row's language badge, for kinds without their own logo.
    case fileData = "file.data"
    case fileAudio = "file.audio"
    case fileVideo = "file.video"
    case fileCode = "file.code"
    /// A session's branch, as its summary in the chat.
    case entityBranch = "entity.branch"
    /// The follow-ups and steering messages waiting to send.
    case entityMessageQueue = "entity.messageQueue"
    /// What a chat has made: its boards, tables, pages.
    case entityMadeThings = "entity.madeThings"

    // MARK: Education: what a feature tip teaches

    case educationToolDetails = "education.toolDetails"
    case educationOutputShortcuts = "education.outputShortcuts"
    case educationAnswerPrompt = "education.answerPrompt"
    case educationSendMode = "education.sendMode"
    case educationCommentSelection = "education.commentSelection"
    case educationMoreTools = "education.moreTools"
}
