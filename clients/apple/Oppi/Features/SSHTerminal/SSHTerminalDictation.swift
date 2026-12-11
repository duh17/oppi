import UIKit

/// Stable identity of a terminal pane for dictation draft storage: the
/// registry's `SSHTerminalIdentity` (`profileID`, `folder`, `rexSession`)
/// plus the optional Rex pane `blockID`. Drafts live while the registry holds
/// the terminal or a screen shows it, and are cleared when the terminal closes,
/// ends, or its screen leaves after Disconnect/drop.
struct SSHTerminalDictationPaneKey: Hashable, Sendable {
    enum Terminal: Hashable, Sendable {
        case registered(SSHTerminalIdentity)
        /// Fallback for standalone preview/test terminals without a saved host profile.
        case ephemeral(UUID)
    }

    let terminal: Terminal
    let blockID: String?

    init(identity: SSHTerminalIdentity, blockID: String? = nil) {
        self.terminal = .registered(identity)
        self.blockID = blockID
    }

    init(terminal: Terminal, blockID: String? = nil) {
        self.terminal = terminal
        self.blockID = blockID
    }
}

/// Shared session-scoped store for all terminal dictation drafts, per-pane
/// discard buffers, and the single active take across terminal windows (iPad
/// split view / Mac Catalyst). One `VoiceInputManager` runs at most one take at
/// a time; keeping `activeTake` here ensures a live/finishing take renders only
/// in its own pane and Stop always files into that pane whichever screen taps it.
@MainActor @Observable
final class SSHTerminalDictationDraftStore {
    struct ActiveTake {
        let token: Int
        let paneKey: SSHTerminalDictationPaneKey
        var textBeforeRecording: String?
        /// Set when the screen that started this take left via Back while
        /// `.processing` was still running, so `endComposer(generation:)` runs
        /// as soon as the take finishes (leaving no stale owner).
        var pendingEndGeneration: Int?
        /// Take identity already dropped while async cancel drains.
        var releasedTake: VoiceCaptureTakeIdentity?
        /// Returns whether the terminal for `paneKey` is still held by the
        /// registry or shown by a screen (`hasScreen`). Checked on settlement
        /// so a final pass finishing after Disconnect + Back drops its draft.
        var isTerminalAlive: (@MainActor () -> Bool)? = nil
    }

    static let shared = SSHTerminalDictationDraftStore()

    var draftsByPane: [SSHTerminalDictationPaneKey: String] = [:]
    var discardedByPane: [SSHTerminalDictationPaneKey: String] = [:]
    @ObservationIgnored var discardTimeoutTasks: [SSHTerminalDictationPaneKey: Task<Void, Never>] = [:]
    @ObservationIgnored var nextTakeToken = 0
    /// The single active listening/processing take across all terminal screens.
    var activeTake: ActiveTake?

    func draft(for paneKey: SSHTerminalDictationPaneKey) -> String {
        draftsByPane[paneKey] ?? ""
    }

    func setDraft(_ text: String, for paneKey: SSHTerminalDictationPaneKey) {
        if text.isEmpty {
            draftsByPane.removeValue(forKey: paneKey)
        } else {
            draftsByPane[paneKey] = text
        }
    }

    func discarded(for paneKey: SSHTerminalDictationPaneKey) -> String? {
        discardedByPane[paneKey]
    }

    /// Removes a single pane's waiting draft and its discard buffer.
    func clearPane(_ paneKey: SSHTerminalDictationPaneKey) {
        draftsByPane.removeValue(forKey: paneKey)
        clearDiscarded(for: paneKey)
    }

    /// Clears a single pane's discard buffer and cancels its expiry timer.
    func clearDiscarded(for paneKey: SSHTerminalDictationPaneKey) {
        discardTimeoutTasks.removeValue(forKey: paneKey)?.cancel()
        discardedByPane.removeValue(forKey: paneKey)
    }

    /// Removes every pane draft and discard buffer belonging to `identity`.
    func clearTerminal(_ identity: SSHTerminalIdentity) {
        clearTerminal(.registered(identity))
    }

    /// Removes every pane draft and discard buffer belonging to `terminal`.
    func clearTerminal(_ terminal: SSHTerminalDictationPaneKey.Terminal) {
        draftsByPane = draftsByPane.filter { $0.key.terminal != terminal }
        for key in Array(discardedByPane.keys) where key.terminal == terminal {
            clearDiscarded(for: key)
        }
    }

    /// Observes `manager.state` while `activeTake?.token == token` and settles
    /// `activeTake` (running any deferred `pendingEndGeneration`) as soon as
    /// `manager.state` returns to `.idle` or `.error` — covering Stop,
    /// auto-finished takes (length limit, interruption, engine loss), and async
    /// cancel drains.
    func watchActiveTakeSettlement(token: Int, manager: VoiceInputManager) {
        guard activeTake?.token == token else { return }
        if !manager.isPreparing, !manager.isRecording, !manager.isProcessing {
            settleActiveTake(token: token, manager: manager)
            return
        }
        withObservationTracking {
            _ = manager.state
        } onChange: { [weak self, weak manager] in
            Task { @MainActor [weak self, weak manager] in
                guard let self, let manager else { return }
                self.watchActiveTakeSettlement(token: token, manager: manager)
            }
        }
    }

    func settleActiveTake(token: Int, manager: VoiceInputManager) {
        guard let active = activeTake, active.token == token else { return }
        activeTake = nil
        if let isTerminalAlive = active.isTerminalAlive, !isTerminalAlive() {
            clearTerminal(active.paneKey.terminal)
        }
        if let pendingGen = active.pendingEndGeneration {
            manager.endComposer(generation: pendingGen)
        }
    }
}

/// The bottom bar's Dictate button: the composer's dictation pipeline
/// (`ComposerShared`, `VoiceInputManager.shared`) feeding a growing bubble
/// over the terminal grid, rather than typing into the shell while speaking.
/// The engine is the person's Voice preference (on-device or server), read
/// again at every start, and the microphone permission prompts are the
/// manager's own.
///
/// Nothing reaches the PTY while a take runs: live words and the tentative tail
/// accumulate in the bubble. At Stop, `VoiceInputManager` runs the same final
/// pass as the chat composer and publishes `DictationFinalPassDiff`; the bubble
/// displays the shared highlight and notice (Show / Undo) along with Insert,
/// Send, Copy, and Dismiss (collapsing the bubble in place to
/// `"Dictation discarded · Undo"`). Starting a new take while text waits in
/// review appends to the waiting text, like the chat composer.
///
/// Drafts, per-pane discard buffers, and the single active take live in
/// `draftStore`, keyed by `SSHTerminalDictationPaneKey`. Across multiple
/// terminal windows (iPad/Mac), a live or finishing take renders only in the
/// pane that started it, and Stop files into that pane whichever screen taps it.
@MainActor @Observable
final class SSHTerminalDictation {
    static let owner = ComposerShared.VoiceInputOwner.terminal

    /// The bubble's current presentation, derived from the active take, the
    /// active pane's unsent draft, or its short-lived discarded undo row. Nil
    /// when the bubble should stay collapsed.
    struct BubbleState: Equatable {
        enum Mode: Equatable {
            case listening
            case processing
            case review
            case discarded
        }

        let mode: Mode
        let text: String
        let volatileSuffixLength: Int
        let finalPass: VoiceFinalPassState?

        var showsActions: Bool {
            mode == .review && !text.isEmpty
        }

        var showsFinalPassNotice: Bool {
            mode == .review && finalPass?.showsNotice == true
        }
    }

    @ObservationIgnored let manager: VoiceInputManager
    @ObservationIgnored let draftStore: SSHTerminalDictationDraftStore
    /// A take that could not start, with the reason.
    @ObservationIgnored var startFailed: (String) -> Void = { _ in }
    /// Builds a liveness predicate captured at take start to check on settle
    /// whether the terminal is still held by the registry or a screen.
    @ObservationIgnored var makeTerminalAliveCheck: () -> (@MainActor () -> Bool) = { { true } }
    /// The currently shown terminal pane key (`SSHTerminalIdentity` + Rex `blockID`).
    private(set) var activePaneKey = SSHTerminalDictationPaneKey(terminal: .ephemeral(UUID()), blockID: nil)
    /// How long a dismissed draft stays restorable before expiring (nil never expires).
    @ObservationIgnored var discardNoticeDuration: Duration? = .seconds(6)
    @ObservationIgnored private var generation: Int?

    init(
        manager: VoiceInputManager = .shared,
        draftStore: SSHTerminalDictationDraftStore = SSHTerminalDictationDraftStore()
    ) {
        self.manager = manager
        self.draftStore = draftStore
    }

    /// The active pane's stopped take text held in review until Insert, Send,
    /// Copy, or Dismiss clears it.
    var draftText: String {
        draftStore.draft(for: activePaneKey)
    }

    /// The active pane's dismissed draft held briefly behind
    /// `"Dictation discarded · Undo"`, or nil for other panes / after expiry.
    var discardedDraft: String? {
        draftStore.discarded(for: activePaneKey)
    }

    /// Switches the active terminal pane. Cancels a still-listening/preparing
    /// take belonging to the previous pane, lets a finishing take (`.processing`)
    /// complete into its original pane's draft, hides the previous pane's review
    /// bubble while preserving its draft, and reveals any waiting draft for `paneKey`.
    func setActivePane(_ paneKey: SSHTerminalDictationPaneKey) {
        guard paneKey != activePaneKey else { return }
        if draftStore.activeTake?.paneKey == activePaneKey {
            cancelRunningCaptureIfNeeded()
        }
        activePaneKey = paneKey
    }

    /// What the button draws. Read in `updateProperties`, so Observation
    /// redraws the button as the take moves.
    var presentation: ComposerShared.MicButtonPresentation {
        ComposerShared.micButtonPresentation(for: manager, owner: Self.owner)
    }

    /// This terminal's take failed while it ran; the manager clears it on its own timer.
    var captureFailure: VoiceCaptureFailure? {
        ComposerShared.captureFailure(manager, owner: Self.owner)
    }

    /// The active final-pass state for this pane's current `draftText`, if any.
    var finalPass: VoiceFinalPassState? {
        let current = draftText
        guard !current.isEmpty else { return nil }
        return ComposerShared.finalPass(manager, owner: Self.owner, currentText: current)
    }

    /// Current bubble state for `activePaneKey`. Reads `manager` and
    /// `draftStore` unconditionally so Observation tracks live transcript ticks,
    /// stop processing, pane switches, discard timeouts, and every final-pass
    /// phase transition inside `updateProperties()`.
    var bubbleState: BubbleState? {
        _ = manager.transcriptPresentationRevision
        let currentDraft = draftStore.draft(for: activePaneKey)
        let currentDiscarded = draftStore.discarded(for: activePaneKey)
        let activeTake = draftStore.activeTake
        let owns = ComposerShared.ownsVoiceInput(manager, owner: Self.owner)
            && (activeTake?.releasedTake == nil || manager.currentCaptureTakeIdentity() != activeTake?.releasedTake)
        // Strict match: a live or finishing take shows ONLY in the pane that started it,
        // never on nil or in a second terminal window on iPad/Mac.
        let takeMatchesPane = activeTake?.paneKey == activePaneKey
        let isPreparing = manager.isPreparing
        let isRecording = manager.isRecording
        let isProcessing = manager.isProcessing
        let liveText = manager.currentTranscript
        let liveVolatile = ComposerShared.volatileSuffixLength(manager: manager, owner: Self.owner)
        let prefix = activeTake?.textBeforeRecording ?? ""
        let activeFinalPass = ComposerShared.finalPass(manager, owner: Self.owner, currentText: currentDraft)

        if owns && takeMatchesPane && (isPreparing || isRecording) {
            let shownText = liveText.isEmpty ? currentDraft : prefix + liveText
            return BubbleState(
                mode: .listening,
                text: shownText,
                volatileSuffixLength: liveText.isEmpty ? 0 : liveVolatile,
                finalPass: nil
            )
        }
        if owns && takeMatchesPane && isProcessing {
            let shownText = liveText.isEmpty ? currentDraft : prefix + liveText
            return BubbleState(
                mode: .processing,
                text: shownText,
                volatileSuffixLength: liveText.isEmpty ? 0 : liveVolatile,
                finalPass: nil
            )
        }
        if !currentDraft.isEmpty {
            return BubbleState(
                mode: .review,
                text: currentDraft,
                volatileSuffixLength: 0,
                finalPass: activeFinalPass
            )
        }
        if currentDiscarded != nil {
            return BubbleState(
                mode: .discarded,
                text: "",
                volatileSuffixLength: 0,
                finalPass: nil
            )
        }
        return nil
    }

    /// Text ready for Insert, Send, Copy, or Dismiss on `activePaneKey`: only
    /// when a stopped take has text waiting in review (never while listening,
    /// finishing, or viewing another pane).
    var pendingActionText: String? {
        guard let state = bubbleState, state.showsActions else { return nil }
        return state.text
    }

    /// The button's one action: start a take (appending to any waiting text on
    /// the current pane), stop the one running (filing it under the pane that
    /// started it, whichever terminal window tapped Stop), or cancel one still
    /// starting. Another owner's take blocks it.
    func toggle(connection: ServerConnection?, responder: UIResponder? = nil) async {
        guard ComposerShared.canControlVoiceInput(manager, owner: Self.owner) else { return }
        switch ComposerShared.micTapAction(for: manager.state) {
        case .start:
            await start(connection: connection, responder: responder)
        case .stop:
            let store = draftStore
            let manager = manager
            let token = store.activeTake?.token
            let paneKey = store.activeTake?.paneKey ?? activePaneKey
            await ComposerShared.stopVoiceInput(
                manager: manager,
                setText: { final in
                    Self.acceptFinishedTake(final, token: token, paneKey: paneKey, in: store)
                },
                getTextBeforeRecording: { store.activeTake?.textBeforeRecording },
                setTextBeforeRecording: { value in
                    if let token, store.activeTake?.token == token {
                        store.activeTake?.textBeforeRecording = value
                    }
                }
            )
            // Settle immediately if Stop already returned `manager.state` to idle;
            // otherwise `watchActiveTakeSettlement` settles when `.processing` ends.
            if let token {
                store.watchActiveTakeSettlement(token: token, manager: manager)
            }
        case .cancelPreparing:
            let store = draftStore
            let token = store.activeTake?.token
            if let token, store.activeTake?.token == token {
                let pendingGen = store.activeTake?.pendingEndGeneration
                store.activeTake = nil
                if let pendingGen { manager.endComposer(generation: pendingGen) }
            }
            await ComposerShared.cancelVoiceInput(
                manager: manager,
                setTextBeforeRecording: { _ in },
                setSuppressKeyboard: { _ in }
            )
        case .ignore:
            break
        }
    }

    private func start(connection: ServerConnection?, responder: UIResponder?) async {
        // Starting a new take ends Undo for this pane's dismissed draft immediately
        // so tapping Undo while the take starts cannot restore text that Stop overwrites.
        clearDiscardedDraft()
        let paneKey = activePaneKey
        let store = draftStore
        let manager = manager
        let baseText = store.draft(for: paneKey)
        store.nextTakeToken += 1
        let token = store.nextTakeToken
        store.activeTake = .init(
            token: token,
            paneKey: paneKey,
            textBeforeRecording: nil,
            pendingEndGeneration: nil,
            releasedTake: nil,
            isTerminalAlive: makeTerminalAliveCheck()
        )
        let keyboardLanguage = KeyboardLanguageResolver.shared.resolveForTake(responder: responder)
        do {
            try await ComposerShared.startVoiceInput(
                manager: manager,
                keyboardLanguage: keyboardLanguage,
                owner: Self.owner,
                baseText: baseText,
                getText: { store.draft(for: paneKey) },
                setText: { text in
                    Self.acceptFinishedTake(text, token: token, paneKey: paneKey, in: store)
                },
                setTextBeforeRecording: { value in
                    if store.activeTake?.token == token {
                        store.activeTake?.textBeforeRecording = value
                    }
                },
                setSuppressKeyboard: { _ in },
                getFocusRequestID: { 0 },
                setFocusRequestID: { _ in },
                prepare: { [weak self] in self?.claim(connection: connection) }
            )
            // Observe `manager.state` returning to idle/error so Stop AND
            // auto-finished takes (length limit, interruption, engine loss)
            // always settle `activeTake` and any deferred `pendingEndGeneration`.
            store.watchActiveTakeSettlement(token: token, manager: manager)
        } catch is CancellationError {
            store.watchActiveTakeSettlement(token: token, manager: manager)
        } catch {
            store.watchActiveTakeSettlement(token: token, manager: manager)
            startFailed(error.localizedDescription)
        }
    }

    private static func acceptFinishedTake(
        _ text: String,
        token: Int?,
        paneKey: SSHTerminalDictationPaneKey,
        in store: SSHTerminalDictationDraftStore
    ) {
        if let token, store.activeTake?.token != token { return }
        store.setDraft(text.trimmingCharacters(in: .whitespacesAndNewlines), for: paneKey)
    }

    /// Copies the active pane's bubble text to the pasteboard without writing to
    /// the PTY, then collapses the bubble.
    @discardableResult
    func copy(writePasteboard: (String) -> Void = { UIPasteboard.general.string = $0 }) -> Bool {
        guard let text = pendingActionText else { return false }
        writePasteboard(text)
        clearDiscardedDraft()
        clearDraft()
        return true
    }

    /// Discards the active pane's unsent review draft while holding it briefly
    /// in place behind `"Dictation discarded · Undo"` until timeout.
    @discardableResult
    func discardDraft() -> Bool {
        guard let text = pendingActionText else { return false }
        let paneKey = activePaneKey
        let store = draftStore
        store.discardTimeoutTasks.removeValue(forKey: paneKey)?.cancel()
        store.setDraft("", for: paneKey)
        store.discardedByPane[paneKey] = text
        guard let duration = discardNoticeDuration else { return true }
        store.discardTimeoutTasks[paneKey] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            if let self, self.activePaneKey == paneKey {
                self.clearDiscardedDraft()
            } else {
                store.clearDiscarded(for: paneKey)
            }
        }
        return true
    }

    /// Restores the active pane's dismissed draft back into the review bubble.
    @discardableResult
    func restoreDiscardedDraft() -> Bool {
        guard let text = draftStore.discarded(for: activePaneKey) else { return false }
        draftStore.clearDiscarded(for: activePaneKey)
        draftStore.setDraft(text, for: activePaneKey)
        return true
    }

    /// Drops the active pane's pending discarded-draft undo buffer immediately.
    func clearDiscardedDraft() {
        draftStore.clearDiscarded(for: activePaneKey)
        if draftText.isEmpty, manager.currentComposerFinalPass?.source == Self.owner.rawValue {
            manager.clearFinalPass()
        }
    }

    /// Undoes the active final pass, restoring the live transcript in the active pane's bubble.
    @discardableResult
    func undoFinalPass() -> Bool {
        guard finalPass != nil, let restored = manager.undoFinalPass() else { return false }
        draftStore.setDraft(restored, for: activePaneKey)
        return true
    }

    /// Clears the active pane's draft text and any matching final-pass state,
    /// collapsing the bubble without disturbing other panes' drafts.
    func clearDraft() {
        if draftStore.activeTake?.paneKey == activePaneKey {
            draftStore.activeTake?.textBeforeRecording = nil
        }
        draftStore.setDraft("", for: activePaneKey)
        if manager.currentComposerFinalPass?.source == Self.owner.rawValue {
            manager.clearFinalPass()
        }
    }

    #if DEBUG
    /// Sets a pane's stopped bubble draft text directly for screenshot previews.
    func debugSetDraftText(_ text: String, forPane paneKey: SSHTerminalDictationPaneKey? = nil) {
        draftStore.setDraft(text, for: paneKey ?? activePaneKey)
    }

    /// Publishes a live (`.recording`) preview owned by the active pane for screenshot previews.
    func debugPublishLivePreview(committedText: String, activeText: String) {
        draftStore.nextTakeToken += 1
        draftStore.activeTake = .init(
            token: draftStore.nextTakeToken,
            paneKey: activePaneKey,
            textBeforeRecording: nil,
            pendingEndGeneration: nil,
            releasedTake: nil
        )
        manager.debugPublishLivePreview(
            owner: Self.owner.rawValue,
            committedText: committedText,
            activeText: activeText
        )
    }

    /// Publishes a finishing (`.processing`) live preview owned by the active pane for screenshot previews.
    func debugPublishProcessingPreview(text: String) {
        draftStore.nextTakeToken += 1
        draftStore.activeTake = .init(
            token: draftStore.nextTakeToken,
            paneKey: activePaneKey,
            textBeforeRecording: nil,
            pendingEndGeneration: nil,
            releasedTake: nil
        )
        manager.debugPublishProcessingPreview(owner: Self.owner.rawValue, text: text)
    }
    #endif

    /// Points the shared manager at this server (the server engine's
    /// credentials and dictionary) and at the current engine preference. A
    /// take, or the comment bubble's mic, then runs on it; `release` gives it back.
    func claim(connection: ServerConnection?) {
        manager.loadPreferences()
        let serverId = connection?.currentServerId ?? connection?.credentials.map { "\($0.host):\($0.port)" } ?? ""
        generation = ComposerShared.prepareStandaloneVoiceInput(
            manager: manager,
            serverId: serverId,
            credentials: connection?.credentials,
            connection: connection,
            playbackInterrupter: connection?.audioPlayer,
            ownedGeneration: generation
        )
    }

    private func cancelRunningCaptureIfNeeded() {
        guard ComposerShared.ownsVoiceInput(manager, owner: Self.owner),
              manager.isPreparing || manager.isRecording else { return }
        let take = ComposerShared.takeIdentityForDismissedComposer(manager: manager, generation: generation)
        draftStore.nextTakeToken += 1
        let pendingGen = draftStore.activeTake?.pendingEndGeneration
        draftStore.activeTake = take.map {
            .init(
                token: draftStore.nextTakeToken,
                paneKey: activePaneKey,
                textBeforeRecording: nil,
                pendingEndGeneration: pendingGen,
                releasedTake: $0
            )
        }
        let manager = manager
        let store = draftStore
        let cancelToken = draftStore.nextTakeToken
        store.watchActiveTakeSettlement(token: cancelToken, manager: manager)
        Task {
            await ComposerShared.cancelVoiceInputOnDismiss(manager: manager, matching: take)
            store.watchActiveTakeSettlement(token: cancelToken, manager: manager)
        }
    }

    /// Cancels a still-starting or listening take owned by this terminal when
    /// leaving, lets a finishing take (`.processing`) complete into its pane's
    /// draft (ending `composerGeneration` as soon as processing settles so no
    /// stale owner lingers), and keeps finished drafts in `draftStore`.
    func release() {
        if draftStore.activeTake?.paneKey == activePaneKey {
            cancelRunningCaptureIfNeeded()
        }
        if let generation {
            if manager.isProcessing, draftStore.activeTake?.paneKey == activePaneKey {
                draftStore.activeTake?.pendingEndGeneration = generation
                self.generation = nil
            } else {
                manager.endComposer(generation: generation)
                self.generation = nil
            }
        }
    }
}

/// Dictate in the bar's pill: the mic at rest, and the composer's own mic
/// chrome (`MicButtonChromeView`: the dictation orb or ring, per Settings)
/// in its place while a take starts, listens, or finishes. The button is one
/// control and one accessibility element whatever it draws, so a tap, the
/// pill's touch strip, and VoiceOver all reach `onTap`, which stops a take
/// that listens.
final class SSHTerminalDictateButton: UIControl {
    /// The orb's side: the pill's height less a little air.
    private static let orbDiameter: CGFloat = SSHTerminalGlassPill.height - 4

    var onTap: () -> Void = {}

    private let rest = SSHTerminalPillButton(
        systemName: SSHTerminalBarAction.dictate.symbol,
        label: SSHTerminalBarAction.dictate.accessibilityLabel,
        identifier: ""
    )
    private let mic = MicButtonChromeView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        for part in [rest, mic] as [UIView] {
            part.translatesAutoresizingMaskIntoConstraints = false
            part.isUserInteractionEnabled = false
            part.isAccessibilityElement = false
            addSubview(part)
        }
        mic.isHidden = true
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = SSHTerminalBarAction.dictate.accessibilityIdentifier
        accessibilityLabel = SSHTerminalBarAction.dictate.accessibilityLabel
        showsLargeContentViewer = true
        largeContentTitle = accessibilityLabel
        largeContentImage = UIImage(systemName: SSHTerminalBarAction.dictate.symbol)
        addAction(UIAction { [weak self] _ in self?.onTap() }, for: .touchUpInside)
        // Below required: a hidden item in the pill's stack collapses to zero.
        let width = widthAnchor.constraint(equalToConstant: SSHTerminalGlassPill.itemWidth)
        width.priority = .required - 1
        NSLayoutConstraint.activate([
            width,
            heightAnchor.constraint(equalToConstant: SSHTerminalGlassPill.height),
            rest.leadingAnchor.constraint(equalTo: leadingAnchor),
            rest.trailingAnchor.constraint(equalTo: trailingAnchor),
            rest.topAnchor.constraint(equalTo: topAnchor),
            rest.bottomAnchor.constraint(equalTo: bottomAnchor),
            mic.centerXAnchor.constraint(equalTo: centerXAnchor),
            mic.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.82 : (isEnabled ? 1 : 0.45) }
    }

    override var isEnabled: Bool {
        didSet { alpha = isEnabled ? 1 : 0.45 }
    }

    /// Whether the take shows as the orb (starting, listening, or finishing).
    var showsTake: Bool { !mic.isHidden }

    func apply(tint: UIColor) {
        rest.apply(tint: tint)
    }

    /// Draws `presentation` (this terminal's take, from `SSHTerminalDictation`).
    /// A take another screen owns leaves the mic dimmed.
    func apply(presentation: ComposerShared.MicButtonPresentation, colors: ComposerThemeColors) {
        let active = presentation.isRecording || presentation.isPreparing || presentation.isProcessing
        rest.isHidden = active
        mic.isHidden = !active
        isEnabled = presentation.isEnabled
        if active {
            mic.colors = colors
            mic.apply(presentation: presentation, accentColor: colors.blue, diameter: Self.orbDiameter)
        }
        accessibilityLabel = if presentation.isProcessing {
            String(localized: "Finishing dictation")
        } else if active {
            String(localized: "Stop dictation")
        } else {
            SSHTerminalBarAction.dictate.accessibilityLabel
        }
        accessibilityValue = active ? presentation.accessibilityValue : nil
        largeContentTitle = accessibilityLabel
    }
}
