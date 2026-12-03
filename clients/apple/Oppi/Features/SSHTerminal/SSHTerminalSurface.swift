import GhosttyVt
import QuartzCore
import UIKit
import UniformTypeIdentifiers

/// What a tap on the terminal grid does.
///
/// - A mouse-reporting app keeps the tap as a click (Herdr's switch, a tmux
///   pane), and with the keyboard up it stays; its bar hides it.
/// - A tap on something it can open (an OSC 8 link, or a path that resolves on
///   the paired server) opens it, as a tapped chat link does, in both modes.
/// - Otherwise the Tap in Terminal setting decides. Keyboard button only (the
///   default): a tap never starts typing, so reading never raises a keyboard
///   by accident; it sends a keyboard or another input's focus away. Tap shows
///   keyboard: a tap raises the terminal's keyboard, taking it from another
///   input, and leaves it up (the keyboard's own hide key sends it away).
enum SSHTerminalTapAction: Equatable {
    case hideKeyboard
    case showKeyboard
    case dismissOtherInput
    case mouseClick
    case openLink
    case nothing

    static func resolve(
        keyboardUp: Bool,
        otherInputFocused: Bool,
        appWantsClicks: Bool,
        onLink: Bool = false,
        mode: AppPreferenceStore.Terminal.TapMode = .keyboardButtonOnly
    ) -> Self {
        // Another input's focus goes first, as before, unless the terminal's
        // own keyboard is up for the program.
        if appWantsClicks { return keyboardUp || !otherInputFocused ? .mouseClick : .dismissOtherInput }
        if onLink { return .openLink }
        switch mode {
        case .keyboardButtonOnly:
            if keyboardUp { return .hideKeyboard }
            return otherInputFocused ? .dismissOtherInput : .nothing
        case .tapShowsKeyboard:
            return keyboardUp ? .nothing : .showKeyboard
        }
    }
}

/// When the grid display link runs, and whether it may request 120 Hz.
struct SSHTerminalDisplayLinkPolicy: Equatable {
    var running: Bool
    var highFrameRate: Bool

    static let normalRate = CAFrameRateRange(minimum: 15, maximum: 60, preferred: 60)
    static let scrollingRate = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    static func resolve(
        hasWindow: Bool,
        sceneActive: Bool,
        needsFullPaint: Bool,
        pictureChanged: Bool,
        renderHeld: Bool,
        scrolling: Bool
    ) -> Self {
        guard hasWindow, sceneActive else {
            return .init(running: false, highFrameRate: false)
        }
        let work = needsFullPaint || pictureChanged || renderHeld || scrolling
        return .init(running: work, highFrameRate: scrolling)
    }
}

/// Mounted work is only the viewport grid, not one UITextView for scrollback.
/// libghostty owns history/reflow/alternate screen; UIKit paints copied cells
/// at fixed positions and supplies UITextInput and physical-key events.
/// Software ⌫ auto-repeats only for UITextInput; UIKeyInput fires once.
final class SSHTerminalGridView: UIView, UITextInput, UIScrollViewDelegate, UIGestureRecognizerDelegate,
    @preconcurrency UIEditMenuInteractionDelegate {
    let channel: SSHTerminalChannel
    let requestPaste: (String?) -> Void
    let followChanged: (Bool) -> Void
    var needsPaint = true
    var keyboardRequest = 0
    var resignRequest = 0
    /// A password prompt appeared (true) or ended (false) on the live screen.
    var secureInputChanged: (Bool) -> Void = { _ in }
    /// The Fill Password key on the keyboard bar was tapped.
    var fillPassword: () -> Void = {}
    /// The user sent the keyboard away with its hide key or a tap: the screen
    /// stops asking for it.
    var keyboardDismissed: () -> Void = {}
    /// The grid took or gave up the keyboard, so its accessory came or went
    /// (`SSHTerminalKeyboardBar.carriesBar`).
    var keyboardOwnershipChanged: () -> Void = {}
    /// Back on the keyboard bar.
    var goBack: () -> Void = {}
    var paintedChangeCount = -1
    /// Rebuilt when `AppFont` rebuilds (Code Font or Code Text Size change)
    /// and snapped to the display scale on layout; a new cell size resizes the
    /// remote terminal on the next layout.
    private var metrics = SSHTerminalCellMetrics.codeFont()
    var cellSize: CGSize { metrics.cellSize }
    private var renderer: SSHTerminalMetalRenderer?
    /// Theme, font, or bounds changed: encode the whole grid even if libghostty
    /// reported no dirty rows.
    private var needsFullPaint = true
    private var paintedSize = CGSize.zero
    private var sceneActive = true
    private var appliedTheme: ThemeID?
    private var appliedColors: SSHTerminalColorTheme?
    private var lastGeometry: SSHTerminalGeometry?
    /// A keyboard transition or leaving the screen: layout inside that motion
    /// does not resize the terminal. The screen sends the settled size itself.
    private var resizeHeld = false
    private var reportGeometryOnLayout = false
    private var keyStrip: SSHTerminalKeyStripView?
    /// The value reported for `isSecureTextEntry`, changed only by
    /// `updateSecureEntry`.
    private var secureEntry = false
    /// The prompt secure entry latched to: the cursor row it appeared on and
    /// its text. A prompt that echoes one mark per key (`pwfeedback`) stops
    /// matching as soon as the secret is typed, so the latch, not a fresh
    /// match, keeps the keyboard secure until that row is left behind.
    struct SecurePrompt: Equatable {
        var row: Int
        var text: String
    }
    private var securePrompt: SecurePrompt?
    /// The output change count of the first check that no longer saw the
    /// prompt. The latch ends only when a check on a later picture of the
    /// shell's output agrees, so one half-drawn frame (a repaint in a
    /// neighbouring Herdr pane that moves the cursor away and back) cannot
    /// drop secure entry under the rest of the secret.
    /// Output, not `changeCount`: a resize from a keyboard transition or a
    /// rotation is a picture too, and it must not stand in for the second look
    /// at a prompt that is still live.
    private var secureOffChanges: Int?
    /// The change count and cursor row of the last completed check, so an
    /// idle frame costs two reads and no string.
    private var secureCheckedChanges = -1
    private var secureCheckedRow = -1
    /// A hardware key is sent from pressesBegan only. While one is down,
    /// insertText/deleteBackward and the edit-menu paste are echoes of the
    /// same press and must not send again. Ended or cancelled presses are
    /// ignored so a stale UIPress cannot swallow software ⌫ repeats.
    private var hardwarePresses = Set<UIPress>()
    /// The keyboard's document, kept equal to what it typed into the shell.
    var textInputStorage = SSHTerminalTextInputStorage()
    weak var inputDelegate: UITextInputDelegate?
    var markedTextStyle: [NSAttributedString.Key: Any]?
    lazy var textInputTokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    var ignoresSoftwareKeyEcho: Bool {
        hardwarePresses.contains { $0.phase != .ended && $0.phase != .cancelled }
    }
    /// UIKit does not repeat pressesBegan for a held key, so repeats are ours.
    private let keyRepeater = SSHTerminalKeyRepeater()
    private var repeatingPress: UIPress?
    var trackpadArrows = SSHTerminalTrackpadArrows()
    private var deleteAcceleration = SSHTerminalDeleteAcceleration()
    /// The highlighted selection, while a drag or its copy highlight shows.
    private var shownSelection: SSHTerminalSelectionSnapshot?
    private lazy var shortcutCommands: [UIKeyCommand] = SSHTerminalHardwareShortcut.allCases.map { shortcut in
        let command = UIKeyCommand(
            title: shortcut.title,
            action: #selector(performHardwareShortcut(_:)),
            input: shortcut.input,
            modifierFlags: .command,
            propertyList: shortcut.rawValue
        )
        command.wantsPriorityOverSystemBehavior = true
        return command
    }
    private var appScroll = SSHTerminalAppScrollAccumulator()
    private var appliedScrollAction = SSHTerminalScrollAction.history
    private var displayLink: CADisplayLink?
    private var displayLinkGeneration: UInt64 = 0
    private(set) var displayLinkTickCount: UInt64 = 0
    private let scrollMeter = SSHTerminalScrollMeter()
    var isDisplayLinkRunning: Bool { displayLink.map { !$0.isPaused } ?? false }
    private let metalHost = SSHTerminalMetalHostView()
    private let historyScroll = SSHTerminalHistoryScrollView()
    private let selectionOverlay = SSHTerminalSelectionOverlay()

    private var longPress: UILongPressGestureRecognizer?
    private var tapRecognizer: UITapGestureRecognizer?
    private var paneSwipe: UIPanGestureRecognizer?
    /// Set while the terminal shows a Rex session. A sideways swipe and
    /// VoiceOver's Next, Previous, and New Pane all move through it, and the
    /// screen slides to show the move.
    var paneStepping: SSHTerminalPaneStepping? { didSet { updatePaneStepping() } }
    /// The slide between panes: what covers the grid while it changes.
    private(set) lazy var paneTransition = SSHTerminalPaneTransition(grid: self)
    /// The name of the pane on the grid, as the bar and VoiceOver say it. Set by
    /// `present`, nil for a shell.
    private(set) var paintedPaneName: String?
    /// The incoming side of a pane swipe: the neighbour pane's own screen while
    /// it is live, painted on this grid's display-link tick.
    private let panePreview = SSHTerminalPanePreview()
    private var tapIgnore = SSHTerminalTapIgnore()
    private var tapSequence = SSHTerminalTapSequence()
    /// A single tap's hide, show or open, waiting out the double-tap window
    /// so a double tap copies the word and does none of them.
    private var pendingTapAction: Task<Void, Never>?
    /// Raises the terminal's keyboard for a tap (Tap shows keyboard), the way
    /// the bar's Type in Terminal does. Unset, the grid takes it itself.
    var requestsKeyboard: (() -> Void)?
    /// The Tap in Terminal setting, read at each tap.
    var tapMode: () -> AppPreferenceStore.Terminal.TapMode = { AppPreferenceStore.Terminal.tapMode() }
    private var dragTarget: SSHTerminalDragTarget?
    private var dragSnapshot: SSHTerminalSelectionSnapshot?
    /// Where a recognized hold started. It becomes a selection or mouse drag
    /// only once the finger moves; a hold lifted in place opens the edit menu.
    private var holdStart: CGPoint?
    /// What the held cell offers: Open and Copy join Paste when it is a link,
    /// a URL, or a path. Cleared when the menu closes.
    private var heldCell: SSHTerminalHeldCell?
    private var heldOpenTarget: SSHTerminalOpenTarget?
    /// The dragged selection the edit menu acts on (Comment, Copy); nil while
    /// the menu is a hold's.
    private var menuSelection: SSHTerminalSelectionSnapshot?
    /// Which comment bubble opened from the menu is the grid's: while it is up,
    /// the selection it comments on stays marked.
    private var commentGeneration = 0
    private var commentOpen = false
    /// Select Text, in a program that takes the mouse: the next hold-drag
    /// selects here instead of going to the program.
    private var selectsTextOnce = false
    private lazy var editMenu = UIEditMenuInteraction(delegate: self)
    /// Where a selection's comment goes, while this terminal takes comments.
    var commentTarget: () -> SSHTerminalCommentTarget? = { nil }
    /// A comment bubble this grid opened came up (true) or closed (false).
    var commentDraftChanged: (Bool) -> Void = { _ in }
    /// An image from Paste or the paste control, for the host to save.
    var pasteImage: (SSHTerminalPastedImage) -> Void = { _ in }
    /// The Open choice for a held cell, if this terminal can open one. The
    /// owner knows the host's folder and whether it is a paired server.
    var openTargetForHeldCell: (SSHTerminalHeldCell) -> SSHTerminalOpenTarget? = { _ in nil }
    /// Runs an Open: a tapped OSC 8 link or the hold menu's Open (no
    /// placement, so it goes where a tapped chat link's would), or one of
    /// the hold menu's pane items.
    var open: (SSHTerminalOpenTarget, PaneOpenPlacement?) -> Void = { _, _ in }
    private var highlightClear: Task<Void, Never>?
    private var highlightGeneration = 0
    private var isSyncingHistoryScroll = false
    /// Whole pixels the grid is drawn above its top history row, so a history
    /// scroll glides between rows. Zero in app scroll modes. A move within a
    /// row changes only this and sets `needsPaint`; the engine's picture is
    /// unchanged, so `onPictureChange` does not fire for it.
    private var historyShiftPixels = 0
    private var paintedShiftPixels = 0
    /// Kitty graphics generation last drawn: an image arriving, being replaced,
    /// or being deleted repaints even when no text row moved.
    private var paintedKittyGeneration: UInt64 = 0
    /// Finger travel shown before UIScrollView's pan starts; see
    /// `SSHTerminalHistoryFingerLead`. `leadStartedFollowing` is set while
    /// that lead is shown and says whether the live screen was followed when
    /// it started, so a tap puts Back to Live state back as it was. Until it
    /// clears, the finger owns the picture: follow state is not published and
    /// the engine does not move the scroll view.
    private var historyLead: CGFloat = 0
    private var leadStartedFollowing: Bool?
    /// contentOffset when a history pan began with a lead shown, until
    /// `commitHistoryLead` hands the lead to the scroll view.
    private var historyDragStart: CGFloat?
    private var lastFollow = true
    private var bar: UIView?
    /// The foreground program's actions, inserted after Paste.
    private var keyActions: [SSHTerminalKeyAction] = []
    private var passwordFillHost: String?
    private(set) var foreground = UIColor.label
    /// The cursor's color: the theme's, or the foreground.
    private var cursorColor: UIColor?
    /// What the incoming side of a swipe paints its cursor with.
    var cursorColorForPreview: UIColor? { cursorColor }

    private var metalLayer: CAMetalLayer? { metalHost.metalLayer }

    init(channel: SSHTerminalChannel, paste: @escaping (String?) -> Void, followChanged: @escaping (Bool) -> Void) {
        self.channel = channel
        requestPaste = paste
        self.followChanged = followChanged
        super.init(frame: .zero)
        SSHTerminalMetalPipeline.prewarm()
        isOpaque = true
        clipsToBounds = true
        metalHost.isUserInteractionEnabled = false
        selectionOverlay.isUserInteractionEnabled = false
        addSubview(metalHost)
        addSubview(selectionOverlay)
        configureHistoryScroll()
        addSubview(historyScroll)
        // The bar's UIPasteControl delivers to paste(itemProviders:). A
        // programmatic UIPasteboard read from a plain button shows iOS's
        // Allow Paste alert and blocks the main thread until it is answered.
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.plainText.identifier, UTType.image.identifier])
        accessibilityIdentifier = "sshTerminal.grid"
        accessibilityLabel = "Terminal. Tap to hide the keyboard. Double-tap a word to copy it. Drag to scroll. Touch and hold for Open, Comment, Copy, and Paste, or hold then drag to select text to comment on or copy."
        addInteraction(editMenu)
        installGestures()
        bar = makeAccessoryBar()
        applyTheme(ThemeRuntimeState.currentThemeID())
        // Every pane's picture change arrives with its block: this grid repaints
        // for the pane it paints, and for the incoming side of a swipe.
        channel.pictureChanged = { [weak self] block in self?.engineChanged(block) }
        channel.snapshotRestored = { [weak self] block in
            guard let self else { return }
            self.paneTransition.snapshotRestored(of: block, expecting: self.paneStepping?.shown())
            guard block == self.channel.presented else { return }
            self.needsPaint = true
            self.requestDisplayLink()
        }
        if let shown = channel.rex?.latest.shown { present(shown) }
        NotificationCenter.default.addObserver(self, selector: #selector(fontPreferencesChanged),
                                               name: AppFont.didRebuildNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Posted on the main thread after `AppFont` rebuilds.
    @objc private func fontPreferencesChanged() {
        metrics = SSHTerminalCellMetrics.codeFont(scale: traitCollection.displayScale)
        renderer?.setMetrics(metrics, scale: max(traitCollection.displayScale, 1))
        panePreview.fontPreferencesChanged()
        needsFullPaint = true
        needsPaint = true
        requestDisplayLink()
        setNeedsLayout()
    }
    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set { _ = newValue } }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set { _ = newValue } }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set { _ = newValue } }
    var smartDashesType: UITextSmartDashesType { get { .no } set { _ = newValue } }
    var smartInsertDeleteType: UITextSmartInsertDeleteType { get { .no } set { _ = newValue } }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set { _ = newValue } }
    var inlinePredictionType: UITextInlinePredictionType { get { .no } set { _ = newValue } }
    /// Secure entry is on only while the live screen's cursor sits after a
    /// password prompt; see `updateSecureEntry`. Third-party keyboards,
    /// dictation, and keyboard learning do not see what is typed then.
    var isSecureTextEntry: Bool { get { secureEntry } set { _ = newValue } }
    var textContentType: UITextContentType? { get { nil } set { _ = newValue } }
    /// Writing Tools rewrites through `replace`, which would type its result.
    var writingToolsBehavior: UIWritingToolsBehavior { get { .none } set { _ = newValue } }
    var keyboardType: UIKeyboardType { get { .asciiCapable } set { _ = newValue } }
    override var inputAccessoryView: UIView? { bar }
    override var keyCommands: [UIKeyCommand]? { shortcutCommands }

    /// A grid moved past a clipping parent is outlined only where it shows.
    override var accessibilityFrame: CGRect {
        get {
            guard let superview, superview.clipsToBounds else { return super.accessibilityFrame }
            let shown = bounds.intersection(superview.convert(superview.bounds, to: self))
            return UIAccessibility.convertToScreenCoordinates(shown.isNull ? .zero : shown, in: self)
        }
        set { super.accessibilityFrame = newValue }
    }

    @objc private func performHardwareShortcut(_ command: UIKeyCommand) {
        guard let raw = command.propertyList as? Int,
              let shortcut = SSHTerminalHardwareShortcut(rawValue: raw) else { return }
        switch shortcut {
        case .copy:
            // Same copy and note as a long-press selection; nothing without one.
            guard let selection = shownSelection else { return }
            channel.copyLocalSelection(selection.text)
            showHighlight(selection, lingering: true)
        case .clearScreen:
            resetTextInput()
            clearHighlight()
            channel.clearScreen()
            syncHistoryScrollFromEngine()
        }
        needsPaint = true
        requestDisplayLink()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        stopDisplayLink()
        if window == nil {
            keyRepeater.stop()
            endScrollVisit()
            // The page is not in view: the swipe renderer kept between drags goes.
            panePreview.releaseRenderer()
            NotificationCenter.default.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: UIApplication.didEnterBackgroundNotification, object: nil)
            return
        }
        setNeedsLayout()
        sceneActive = window?.windowScene?.activationState == .foregroundActive
        needsPaint = true
        needsFullPaint = true
        requestDisplayLink()
        let center = NotificationCenter.default
        center.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
        center.removeObserver(self, name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneBecameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneResignedActive), name: UIApplication.willResignActiveNotification, object: nil)
        center.removeObserver(self, name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        center.removeObserver(self, name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(releaseSwipeRenderer), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        center.addObserver(self, selector: #selector(releaseSwipeRenderer), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    /// Memory is short or the app went to the background: the swipe's renderer goes.
    @objc private func releaseSwipeRenderer() {
        panePreview.releaseRenderer()
    }

    @objc private func sceneBecameActive() {
        sceneActive = true
        needsPaint = true
        needsFullPaint = true
        requestDisplayLink()
        // Nothing painted while the scene was inactive (Face ID, Control Center,
        // the notification pull-down), so a password prompt that arrived then
        // has not turned secure entry on. Look at the screen now, not on the
        // next display-link tick, so no key can land on the ordinary keyboard.
        drawFrame()
    }

    @objc private func sceneResignedActive() {
        sceneActive = false
        endScrollVisit()
        stopDisplayLink()
    }

    func requestDisplayLink() {
        displayLinkGeneration &+= 1
        startDisplayLinkIfNeeded()
        displayLink?.isPaused = false
    }

    private func startDisplayLinkIfNeeded() {
        guard window != nil, sceneActive else { return }
        if let displayLink {
            displayLink.isPaused = false
            return
        }
        scrollMeter.linkRestarted()
        let link = CADisplayLink(target: DisplayTarget(self), selector: #selector(DisplayTarget.tick(_:)))
        link.preferredFrameRateRange = SSHTerminalDisplayLinkPolicy.normalRate
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func pauseDisplayLink() {
        displayLink?.isPaused = true
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    /// A finger is on local history, or it is still coasting.
    var isHistoryScrolling: Bool {
        historyScroll.isTracking || historyScroll.isDragging || historyScroll.isDecelerating
    }

    private func applyFrameRate(scrolling: Bool) {
        let desired = scrolling
            ? SSHTerminalDisplayLinkPolicy.scrollingRate
            : SSHTerminalDisplayLinkPolicy.normalRate
        displayLink?.preferredFrameRateRange = desired
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        // The slide's views live beside the grid, in its parent.
        if newSuperview == nil { paneTransition.cancel() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        paneTransition.gridLaidOut()
        guard bounds.width > 0, bounds.height > 0 else { return }
        metalHost.frame = bounds
        selectionOverlay.frame = bounds
        historyScroll.frame = bounds
        if bounds.size != paintedSize {
            paintedSize = bounds.size
            // The program redraws for the new size (a keyboard, a rotation), so
            // a marked selection no longer sits on its text.
            clearHighlight()
            needsFullPaint = true
            needsPaint = true
            requestDisplayLink()
        }
        // Zero until the view has a window; a zero scale would size the PTY and
        // the grid at zero pixels. didMoveToWindow queues another layout pass.
        let scale = traitCollection.displayScale
        guard scale > 0 else { return }
        metrics = metrics.snapped(to: scale)
        if let metalLayer {
            metalLayer.contentsScale = scale
            let drawable = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            if metalLayer.drawableSize != drawable {
                metalLayer.drawableSize = drawable
                needsFullPaint = true
                needsPaint = true
                requestDisplayLink()
            }
        }
        renderer?.setMetrics(metrics, scale: scale)
        if !resizeHeld, let geometry = geometry(for: bounds.size),
           geometry != lastGeometry || reportGeometryOnLayout {
            lastGeometry = geometry
            reportGeometryOnLayout = false
            channel.resize(geometry)
            needsPaint = true
        }
        syncHistoryScrollFromEngine()
        updateTouchMode()
    }

    /// The terminal grid that fits `size` with the current cell metrics.
    func geometry(for size: CGSize) -> SSHTerminalGeometry? {
        let scale = traitCollection.displayScale
        guard size.width > 0, size.height > 0, scale > 0 else { return nil }
        return SSHTerminalGridInset.geometry(size: size, cell: metrics.snapped(to: scale).cellSize, scale: scale)
    }

    /// Where the renderer draws column 0 in this view.
    private var columnOriginX: CGFloat {
        SSHTerminalGridInset.originX(
            width: bounds.width, columns: channel.engine.geometry.columns,
            cellWidth: cellSize.width, scale: max(traitCollection.displayScale, 1)
        )
    }

    func holdResize() {
        resizeHeld = true
    }

    /// The next layout reports the current size even if it matches the last
    /// one; the channel drops a same-size repeat.
    func releaseResize() {
        guard resizeHeld else { return }
        resizeHeld = false
        reportGeometryOnLayout = true
        setNeedsLayout()
    }

    /// Only a different theme or host colors change colors.
    /// The new default background then repaints the whole grid. `colors` are
    /// the host's Ghostty colors: what they leave unset keeps the app theme's.
    func applyTheme(_ themeID: ThemeID, colors: SSHTerminalColorTheme? = nil) {
        guard themeID != appliedTheme || colors != appliedColors else { return }
        appliedTheme = themeID
        appliedColors = colors
        let theme = themeID.appTheme
        foreground = colors?.foreground.map(UIColor.init) ?? theme.text.primary
        let background = colors?.background.map(UIColor.init) ?? theme.bg.primary
        cursorColor = colors?.cursor.map(UIColor.init)
        selectionOverlay.fill = colors?.selectionBackground.map(UIColor.init)
        backgroundColor = background
        metalHost.backgroundColor = background
        bar?.backgroundColor = .clear
        bar?.tintColor = foreground
        applyKeyStripTheme(background: background)
        let dark = SSHTerminalColorTheme.isDark(background: colors?.background, fallback: themeID.preferredColorScheme != .light)
        channel.setColors(SSHTerminalEngine.Colors(
            foreground: foreground.terminalRGB, background: background.terminalRGB, dark: dark,
            palette: SSHTerminalColorTheme.paletteEntries(themeID, colors: colors),
            cursor: colors?.cursor.map { GhosttyColorRgb(r: $0.r, g: $0.g, b: $0.b) }
        ))
        historyScroll.indicatorStyle = dark ? .white : .black
        needsFullPaint = true
        needsPaint = true
        requestDisplayLink()
    }

    /// One display-link tick: snapshot the engine and encode the complete grid
    /// when it changed. Returns true when the gate can be consumed: a frame
    /// was submitted, the snapshot had nothing new to draw, or encode reported
    /// a deterministic miss. Transient misses (pipeline not ready, ring full,
    /// nil drawable, nil command buffer/encoder) leave `needsPaint` set.
    /// Deterministic misses still set `needsFullPaint` so a later changeCount,
    /// theme, font, or bounds change retries.
    @discardableResult
    func presentIfNeeded() -> Bool {
        guard window != nil, sceneActive, bounds.width > 0, bounds.height > 0 else { return false }
        guard let renderer = rendererIfReady() else { return false }
        if renderer.inFlightCount >= SSHTerminalMetalRenderer.ringSize { return false }
        guard let metalLayer else { return false }
        let frame = SSHTerminalScrollPerf.interval("engineFrame") { channel.engine.frame() }
        // Never shift toward a side with no captured rows (the live bottom).
        let shift = frame.rowsBelowViewport > 0 ? historyShiftPixels : 0
        let shouldDraw = needsFullPaint || !frame.rebuiltRows.isEmpty || shift != paintedShiftPixels
            || frame.kittyGeneration != paintedKittyGeneration
        if !shouldDraw { return true }
        metalLayer.device = renderer.device
        let scale = max(traitCollection.displayScale, 1)
        if metalLayer.drawableSize.width < 1 {
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        }
        guard let drawable = metalLayer.nextDrawable() else {
            needsFullPaint = true
            return false
        }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        (cursorColor ?? foreground).withAlphaComponent(0.65).getRed(&r, green: &g, blue: &b, alpha: &a)
        let cursor = SIMD4<Float>(Float(r), Float(g), Float(b), Float(a))
        let cost = SSHTerminalScrollPerf.interval("encode") {
            renderer.encode(
                frame: frame, cursorColor: cursor, drawable: drawable, fullRebuild: needsFullPaint,
                shiftPixels: shift
            )
        }
        if cost.submitted {
            needsFullPaint = false
            paintedShiftPixels = shift
            paintedKittyGeneration = frame.kittyGeneration
            return true
        }
        needsFullPaint = true
        // Pack/staging cannot succeed on retry with the same grid and metrics.
        // Consume the gate so tick does not re-rasterize at 60 Hz.
        return cost.miss == .deterministic
    }

    private func rendererIfReady() -> SSHTerminalMetalRenderer? {
        if let renderer { return renderer }
        guard let pipeline = SSHTerminalMetalPipeline.peek() else {
            SSHTerminalMetalPipeline.prewarm()
            return nil
        }
        let scale = max(traitCollection.displayScale, 1)
        guard let built = try? SSHTerminalMetalRenderer(pipeline: pipeline, metrics: metrics, scale: scale) else {
            return nil
        }
        metalLayer?.device = built.device
        renderer = built
        return built
    }

    func insertText(_ text: String) {
        applyTextInput(textInputStorage.insertText(text, hardwareKeysDown: ignoresSoftwareKeyEcho))
    }

    func deleteBackward() {
        applyTextInput(textInputStorage.deleteBackward(hardwareKeysDown: ignoresSoftwareKeyEcho))
    }

    /// Types dictated words into the shell: one write, no Return, no one-shot
    /// modifier, and the paste confirmation for text that could run a command.
    /// A program that asked for bracketed paste gets them bracketed, so it
    /// inserts them as text instead of reading keys; otherwise, and for text
    /// that starts with punctuation (it grows the word before the cursor, and a
    /// program may set a paste apart: pi spaces off a pasted path), they are
    /// typed as keys. The keyboard's document then starts over.
    func typeDictation(_ text: String) {
        resetTextInput()
        let attaches = text.first.map { $0.isPunctuation || $0.isSymbol } ?? false
        if channel.engine.bracketedPaste, !attaches, !SSHTerminalEngine.pasteNeedsConfirmation(text) {
            try? channel.paste(text)
        } else {
            applyTextInput([.edit(deleting: 0, text: text)])
        }
        resetTextInput()
    }

    /// Writes what the keyboard's document produced. Whenever the shell's
    /// line stops matching the document (Return, Tab, a key a one-shot
    /// modifier changed, a word delete, text sent to paste confirmation),
    /// the document starts over.
    func applyTextInput(_ actions: [SSHTerminalTextInputStorage.Action]) {
        guard !actions.isEmpty else { return }
        defer { showModifiers() }
        for action in actions {
            switch action {
            case .insert(let text):
                deleteAcceleration.reset()
                // A lone Return is Enter; any other text that could run a
                // command takes the paste confirmation.
                if text != "\n", text != "\r", SSHTerminalEngine.pasteNeedsConfirmation(text) {
                    requestPaste(text)
                    resetTextInput()
                    return
                }
                let modified = channel.modifierLatch.modifiers != 0
                for character in text {
                    let piece = String(character)
                    let key = Self.logicalKey(piece)
                    channel.key(key, text: key == GHOSTTY_KEY_ENTER || key == GHOSTTY_KEY_TAB ? "" : piece)
                }
                if modified || text.contains(where: { $0.isNewline || $0 == "\t" }) { resetTextInput() }
            case .edit(let deleting, let text):
                deleteAcceleration.reset()
                // One write without the one-shot latch: a modifier armed for
                // the next key must not turn the first letter into Ctrl-C.
                var bytes = SSHTerminalScrollCoalescing.encodeRepeated(deleting) {
                    channel.engine.key(GHOSTTY_KEY_BACKSPACE)
                }
                // A newline anywhere in the text, even alone, asks first.
                if SSHTerminalEngine.pasteNeedsConfirmation(text) || text.contains(where: \.isNewline) {
                    if !bytes.isEmpty { channel.send(bytes) }
                    requestPaste(text)
                    resetTextInput()
                    return
                }
                for character in text {
                    let piece = String(character)
                    let key = Self.logicalKey(piece)
                    bytes.append(channel.engine.key(key, text: key == GHOSTTY_KEY_TAB ? "" : piece))
                }
                channel.send(bytes)
                if text.contains("\t") { resetTextInput() }
            case .backspace:
                let word = deleteAcceleration.softwareDeletesWord(at: CACurrentMediaTime())
                // A one-shot Alt or Ctrl makes ⌫ another key (Alt-⌫ deletes
                // a word in readline), so the document starts over.
                let modified = channel.modifierLatch.modifiers != 0
                sendBackspace(word: word)
                if word || modified { resetTextInput() }
            }
        }
    }

    /// A word delete is Ctrl-W, encoded for the app's keyboard protocol, and
    /// only on the primary screen; see `SSHTerminalDeleteAcceleration`.
    @discardableResult
    private func sendBackspace(word: Bool) -> Bool {
        if word, channel.modifierLatch.modifiers == 0, !channel.engine.alternateScreen {
            return channel.key(GHOSTTY_KEY_W, text: "w", modifiers: GhosttyMods(GHOSTTY_MODS_CTRL))
        }
        return channel.key(GHOSTTY_KEY_BACKSPACE)
    }

    /// One write for the trackpad travel since the last frame. Arrows follow
    /// the app's cursor-key mode and do not spend a Ctrl or Alt latch.
    func flushTrackpadArrows() {
        let steps = trackpadArrows.takePending()
        guard !steps.isEmpty, channel.connected, !channel.inputClosed else { return }
        var bytes = SSHTerminalScrollCoalescing.encodeRepeated(abs(steps.columns)) {
            channel.engine.key(steps.columns < 0 ? GHOSTTY_KEY_ARROW_LEFT : GHOSTTY_KEY_ARROW_RIGHT)
        }
        bytes.append(SSHTerminalScrollCoalescing.encodeRepeated(abs(steps.rows)) {
            channel.engine.key(steps.rows < 0 ? GHOSTTY_KEY_ARROW_UP : GHOSTTY_KEY_ARROW_DOWN)
        })
        channel.send(bytes)
    }

    /// Input that bypasses the keyboard's document may change the shell's
    /// line or move its cursor, so the document starts over, and the
    /// keyboard is told so it stops editing text that is gone. A
    /// composition in progress is the input method's and stays.
    func resetTextInput() {
        var restarted = textInputStorage
        restarted.restart()
        guard restarted != textInputStorage else { return }
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        textInputStorage = restarted
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
    }

    private func accessoryKey(_ key: GhosttyKey) {
        resetTextInput()
        channel.key(key)
        showModifiers()
    }
    func showModifiers() {
        keyStrip?.showModifiers()
    }
    /// What a single tap does is `SSHTerminalTapAction`'s call.
    ///
    /// The recognizer does not wait for double-tap failure, so a mouse click
    /// stays immediate. Hiding or raising the keyboard and opening a link wait
    /// out the double-tap window instead (`afterDoubleTapWindow`). Tap 2 only
    /// copies the word captured under the finger at tap 1, before any
    /// first-responder change, and cancels tap 1's waiting action.
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        handleTap(at: gesture.location(in: self), now: CACurrentMediaTime())
    }

    /// Backup when tap 1 hid the keyboard and the second single-tap is lost.
    /// Copies the tap-1 snapshot only; never runs the single-tap action.
    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        copyPendingWord()
    }

    func handleTap(at point: CGPoint, now: TimeInterval) {
        if tapIgnore.consumeTap() { return }
        dismissSelection()
        let cell = self.cell(at: point)
        let snapshot = channel.engine.selectWord(column: cell.column, row: cell.row)
        switch tapSequence.recognize(location: point, time: now, snapshot: snapshot) {
        case .firstTap:
            performSingleTap(at: point)
        case .secondTap:
            copyPendingWord()
        }
    }

    private func performSingleTap(at point: CGPoint) {
        let otherFocused = window.map { Self.hasFirstResponder(in: $0) } ?? false
        let appWantsClicks = channel.connected && channel.engine.mouseTracking
        // A program that takes clicks gets the tap, as in a desktop terminal
        // where a plain click on a link goes to the program, so nothing is
        // resolved for it.
        let target = appWantsClicks ? nil : openTarget(at: point)
        let action = SSHTerminalTapAction.resolve(
            keyboardUp: isFirstResponder,
            otherInputFocused: otherFocused,
            appWantsClicks: appWantsClicks,
            onLink: target != nil,
            mode: tapMode()
        )
        switch action {
        case .hideKeyboard:
            // Same as the hide key: a tap that sends the keyboard away is the
            // user's choice, not an automatic switch to undo later.
            afterDoubleTapWindow { grid in
                grid.keyboardDismissed()
                _ = grid.resignFirstResponder()
            }
        case .showKeyboard:
            afterDoubleTapWindow { grid in
                if let requestsKeyboard = grid.requestsKeyboard { requestsKeyboard() } else { _ = grid.becomeFirstResponder() }
            }
        case .openLink:
            guard let target else { return }
            afterDoubleTapWindow { grid in grid.open(target, nil) }
        case .dismissOtherInput:
            cancelTapAction()
            window?.endEditing(true)
        case .mouseClick:
            cancelTapAction()
            resetTextInput()
            let cell = self.cell(at: point)
            channel.mouse(.click, column: cell.column, row: cell.row)
        case .nothing:
            cancelTapAction()
        }
    }

    /// What a tap at `point` opens: an OSC 8 link, or a URL or path the
    /// terminal resolves (on a path, only on the paired server's home).
    private func openTarget(at point: CGPoint) -> SSHTerminalOpenTarget? {
        let cell = self.cell(at: point)
        return channel.engine.heldCell(column: cell.column, row: cell.row).flatMap(openTargetForHeldCell)
    }

    /// Runs a single tap's hide, show, or open once a second tap can no
    /// longer land, so a double tap copies the word and does none of them.
    /// Mouse clicks stay immediate.
    private func afterDoubleTapWindow(_ action: @escaping @MainActor (SSHTerminalGridView) -> Void) {
        cancelTapAction()
        pendingTapAction = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(SSHTerminalTapSequence.doubleTapTimeout))
            guard !Task.isCancelled, let self else { return }
            self.pendingTapAction = nil
            action(self)
        }
    }

    private func cancelTapAction() {
        pendingTapAction?.cancel()
        pendingTapAction = nil
    }

    private func copyPendingWord() {
        cancelTapAction()
        guard let snapshot = tapSequence.takePendingSnapshot() else { return }
        channel.copyLocalSelection(snapshot.text)
        showHighlight(snapshot, lingering: true)
        needsPaint = true
    }

    func backToLive() {
        clearHistoryLead()
        channel.engine.backToLive()
        syncHistoryScrollFromEngine()
        needsPaint = true
    }

    private static func hasFirstResponder(in view: UIView) -> Bool {
        view.isFirstResponder || view.subviews.contains { hasFirstResponder(in: $0) }
    }

    override func becomeFirstResponder() -> Bool {
        // Hide shortcut-bar items such as Write with Siri, which insert text.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        let became = super.becomeFirstResponder()
        if became { keyboardOwnershipChanged() }
        return became
    }

    /// The viewport cell drawn under `point`, including a history scroll that
    /// stopped between rows.
    private func cell(at point: CGPoint) -> (column: Int, row: Int) {
        let shift = CGFloat(historyShiftPixels) / max(traitCollection.displayScale, 1)
        let column = Int(((point.x - columnOriginX) / cellSize.width).rounded(.down))
        let lastColumn = max(0, channel.engine.geometry.columns - 1)
        return (min(max(0, column), lastColumn), Int((point.y + shift) / cellSize.height))
    }
    /// The edit menu's Paste. iOS grants that read without the Allow Paste alert.
    /// Text wins over an image when the clipboard holds both.
    override func paste(_ sender: Any?) {
        guard !ignoresSoftwareKeyEcho else { return }
        resetTextInput()
        let board = UIPasteboard.general
        if !board.hasStrings, let image = SSHTerminalPastedImage(pasteboard: board) {
            pasteImage(image)
            return
        }
        requestPaste(board.string)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            return UIPasteboard.general.hasStrings || UIPasteboard.general.hasImages
        }
        return super.canPerformAction(action, withSender: sender)
    }

    /// The edit menu: a dragged selection's (Comment, Copy), or a hold's. A
    /// held word gets Comment, Copy, and Paste, with Open beside them on a link,
    /// URL, or path; a cell with nothing to open or copy keeps the system's
    /// Paste-only menu (`nil` shows the system's).
    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        if let selection = menuSelection {
            return Self.selectionMenu(
                comment: commentActions(for: selection),
                copy: { [weak self] in self?.copySelection(selection) }
            )
        }
        let held = heldCell
        let offersSelectText = channel.connected && channel.engine.mouseTracking
        return Self.holdMenu(
            held: held,
            target: heldOpenTarget,
            paneItems: heldOpenTarget.flatMap(paneItems(for:)),
            comment: held.map { commentActions(for: SSHTerminalSelectionSnapshot(text: $0.text, spans: $0.spans)) } ?? [],
            canPaste: canPerformAction(#selector(paste(_:)), withSender: nil),
            open: { [weak self] target in self?.open(target, nil) },
            copy: { [weak self] in self?.copyHeldWord() },
            copyLink: { [weak self] in self?.copyHeldLink() },
            paste: { [weak self] in self?.paste(nil) },
            selectText: offersSelectText ? { [weak self] in self?.selectsTextOnce = true } : nil
        )
    }

    /// A menu closed without a comment leaves nothing marked. Copy's short
    /// flash plays out on its own.
    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        willDismissMenuFor configuration: UIEditMenuConfiguration,
        animator: any UIEditMenuInteractionAnimating
    ) {
        animator.addCompletion { [weak self] in
            guard let self else { return }
            self.menuSelection = nil
            if !self.commentOpen, self.highlightClear == nil { self.clearHighlight() }
        }
    }

    /// The mic and Comment (`ReviewCommentSelectionMenuBuilder.commentActions`)
    /// for `selection`, which open the comment bubble on it; none while the
    /// terminal takes no comments or the selection is blank.
    private func commentActions(for selection: SSHTerminalSelectionSnapshot) -> [UIMenuElement] {
        let text = ReviewCommentSelectionTextFormatter.normalizedSelectedText(selection.text)
        guard !text.isEmpty, let target = commentTarget() else { return [] }
        return ReviewCommentSelectionMenuBuilder.commentActions(router: target.router) { [weak self] startsDictation in
            self?.openComment(on: selection, text: text, target: target, startsDictation: startsDictation)
        }
    }

    /// The full-screen viewers' comment bubble, anchored on the selection, which
    /// stays marked until the bubble closes.
    private func openComment(
        on selection: SSHTerminalSelectionSnapshot,
        text: String,
        target: SSHTerminalCommentTarget,
        startsDictation: Bool
    ) {
        FeatureEducationTips.markReviewCommentCreated()
        target.willOpen()
        commentGeneration &+= 1
        let generation = commentGeneration
        commentOpen = true
        commentDraftChanged(true)
        showHighlight(selection, lingering: false)
        needsPaint = true
        let anchor = highlightBounds ?? CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
        ReviewCommentInlineDraftPresenter.present(
            sourceView: self,
            anchorRect: anchor,
            request: ReviewCommentSelectionRequest(selectedText: text, source: target.source, startsDictation: startsDictation),
            router: target.router,
            onDismiss: { [weak self] in
                // A bubble this grid opened since owns the mark.
                guard let self, self.commentGeneration == generation else { return }
                self.commentOpen = false
                self.commentDraftChanged(false)
                self.clearHighlight()
            }
        )
    }

    /// A tap or a scroll ends the marked selection and its menu. The selection a
    /// comment bubble is open on stays.
    private func dismissSelection() {
        guard !commentOpen, shownSelection != nil || menuSelection != nil else { return }
        menuSelection = nil
        editMenu.dismissMenu()
        if highlightClear == nil { clearHighlight() }
    }

    /// The chat link menu's pane choices (Open Here, a new pane to the right
    /// or below, Open in Pane ▸), from the pane this terminal sits in. A web
    /// page offers only the new panes, as a chat's does. Nil on a compact
    /// window.
    private func paneItems(for target: SSHTerminalOpenTarget) -> UIMenu? {
        let isWebPage = target.hostLabel != nil
        return PaneOpenMenu.section(near: self, includesOpenHere: !isWebPage, offersOtherPanes: !isWebPage) { [weak self] placement in
            self?.open(target, placement)
        }
    }

    /// A dragged selection's menu: the mic and Comment, then Copy.
    static func selectionMenu(comment: [UIMenuElement], copy: @escaping () -> Void) -> UIMenu {
        UIMenu(children: comment + [UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in copy() }])
    }

    /// The items a hold menu shows, in order: Open when the cell can open
    /// something, then the pane choices, Copy Link for an OSC 8 link's
    /// address, the mic and Comment (`comment`, for the word the cell shows),
    /// Copy for that word (not repeated when the text is the address), Paste,
    /// and Select Text while a program takes the mouse (`selectText`). A cell
    /// with nothing to open and nothing to copy keeps the system's menu,
    /// unless it offers Select Text.
    static func holdMenu(
        held: SSHTerminalHeldCell?,
        target: SSHTerminalOpenTarget?,
        paneItems: UIMenu? = nil,
        comment: [UIMenuElement] = [],
        canPaste: Bool,
        open: @escaping (SSHTerminalOpenTarget) -> Void,
        copy: @escaping () -> Void,
        copyLink: @escaping () -> Void,
        paste: @escaping () -> Void,
        selectText: (() -> Void)? = nil
    ) -> UIMenu? {
        var items: [UIMenuElement] = []
        if let target {
            items.append(UIAction(
                title: openTitle(for: target),
                image: UIImage(systemName: "arrow.up.forward.app")
            ) { _ in open(target) })
            if let paneItems { items.append(paneItems) }
        }
        if let held, let link = linkText(for: held) {
            items.append(UIAction(title: copyLinkTitle(for: link), image: UIImage(systemName: "link")) { _ in copyLink() })
        }
        if let held, copyText(for: held) != nil { items += comment }
        if let held, let text = copyText(for: held), text != held.hyperlink {
            items.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in copy() })
        }
        guard !items.isEmpty || selectText != nil else { return nil }
        if canPaste {
            items.append(UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { _ in paste() })
        }
        if let selectText {
            items.append(UIAction(title: "Select Text", image: UIImage(systemName: "selection.pin.in.out")) { _ in selectText() })
        }
        return UIMenu(children: items)
    }

    /// The item names where Open goes: the site for a page, the file for a
    /// path, so the destination is visible before the tap.
    static func openTitle(for target: SSHTerminalOpenTarget) -> String {
        switch target {
        case .web(_, let host): return host.isEmpty ? "Open Link" : "Open \(host)"
        case .path(let path, _):
            let name = path.split(separator: "/").last.map(String.init) ?? ""
            return name.isEmpty ? "Open" : "Open \(name)"
        }
    }

    /// The accessory bar's UIPasteControl. Its tap is the consent, so there is
    /// no alert, and the text or image loads off the main thread.
    override func paste(itemProviders: [NSItemProvider]) {
        resetTextInput()
        if let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: String.self) }) {
            _ = provider.loadObject(ofClass: String.self) { [weak self] text, _ in
                Task { @MainActor in self?.requestPaste(text) }
            }
            return
        }
        guard let provider = itemProviders.first(where: { SSHTerminalPastedImage.imageType(in: $0) != nil }),
              let type = SSHTerminalPastedImage.imageType(in: provider) else {
            requestPaste(nil)
            return
        }
        _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { [weak self] data, _ in
            let image = data.map { SSHTerminalPastedImage(data: $0, type: type) }
            Task { @MainActor in
                if let image { self?.pasteImage(image) } else { self?.requestPaste(nil) }
            }
        }
    }
    override func resignFirstResponder() -> Bool {
        hardwarePresses.removeAll()
        textInputStorage.reset()
        deleteAcceleration.reset()
        trackpadArrows.end()
        _ = trackpadArrows.takePending()
        keyRepeater.stop()
        keyStrip?.stopRepeating()
        let resigned = super.resignFirstResponder()
        if resigned { keyboardOwnershipChanged() }
        return resigned
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        if presses.contains(where: { $0.key != nil }) { resetTextInput() }
        for press in presses {
            guard let key = press.key else { unhandled.insert(press); continue }
            hardwarePresses.insert(press)
            // Modifier keys alone (HID 0xE0...0xE7) send nothing and must not
            // spend the one-shot modifiers.
            if (0xE0...0xE7).contains(key.keyCode.rawValue) { continue }
            // ⌘C and ⌘K run as key commands (`keyCommands`), never here.
            if SSHTerminalHardwareShortcut.matching(input: key.charactersIgnoringModifiers, modifiers: key.modifierFlags) != nil {
                unhandled.insert(press)
                continue
            }
            if key.modifierFlags.contains(.command), key.charactersIgnoringModifiers.lowercased() == "v" {
                requestPaste(UIPasteboard.general.string)
                continue
            }
            // iOS hands ⌘. over as Esc: the period key, no modifiers, and
            // the Esc input string as its characters.
            let escape = key.characters == UIKeyCommand.inputEscape
            let physical = escape ? GHOSTTY_KEY_ESCAPE
                : Self.physicalKey(key.keyCode) ?? Self.logicalKey(key.charactersIgnoringModifiers)
            var mods: GhosttyMods = 0
            if key.modifierFlags.contains(.control) { mods |= GhosttyMods(GHOSTTY_MODS_CTRL) }
            if key.modifierFlags.contains(.alternate) { mods |= GhosttyMods(GHOSTTY_MODS_ALT) }
            if key.modifierFlags.contains(.shift) { mods |= GhosttyMods(GHOSTTY_MODS_SHIFT) }
            if key.modifierFlags.contains(.command) { mods |= GhosttyMods(GHOSTTY_MODS_SUPER) }
            guard let characters = Self.hardwareCharacters(key) else { continue }
            // UIKit names special keys with input strings (UIKeyInputEscape),
            // never text for the shell.
            let text = escape || characters.unicodeScalars.contains { $0.value < 32 || $0.value == 127 || (0xf700...0xf8ff).contains($0.value) }
                ? "" : characters
            // Snapshot for repeats, but only key() may consume the latch.
            let repeatMods = mods | channel.modifierLatch.modifiers
            let accepted = channel.key(physical, text: text, modifiers: mods)
            showModifiers()
            guard accepted else { continue }
            // The held key repeats with the modifiers it was pressed with
            // (including a spent one-shot Ctrl); DECCKM is read at each encode.
            // A plain ⌫ held past a second deletes words.
            repeatingPress = press
            let pressedAt = CACurrentMediaTime()
            let plainDelete = physical == GHOSTTY_KEY_BACKSPACE && repeatMods == 0
            keyRepeater.start { [weak self] in
                guard let self, self.channel.connected else { return false }
                let accepted: Bool
                if plainDelete {
                    let held = CACurrentMediaTime() - pressedAt
                    accepted = self.sendBackspace(word: SSHTerminalDeleteAcceleration.hardwareDeletesWord(heldFor: held))
                } else {
                    accepted = self.channel.key(physical, text: text, modifiers: repeatMods)
                }
                self.showModifiers()
                return accepted
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    private func stopRepeating(_ presses: Set<UIPress>) {
        hardwarePresses.subtract(presses)
        if let repeatingPress, presses.contains(repeatingPress) {
            keyRepeater.stop()
            self.repeatingPress = nil
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        stopRepeating(presses)
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        stopRepeating(presses)
        super.pressesCancelled(presses, with: event)
    }

    @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
        // A hold that drifted before it began puts the grid back first, so
        // the selection starts on the text that is shown.
        if gesture.state == .began { endHistoryLead() }
        let location = gesture.location(in: self)
        let cell = self.cell(at: location)
        let scale = max(traitCollection.displayScale, 1)
        let surface = CGPoint(x: (location.x - columnOriginX) * scale, y: location.y * scale + CGFloat(historyShiftPixels))
        switch gesture.state {
        case .began:
            tapIgnore.arm()
            tapSequence.reset()
            cancelTapAction()
            dismissSelection()
            historyScroll.isScrollEnabled = false
            holdStart = location
            dragSnapshot = nil
        case .changed:
            if dragTarget == nil, let start = holdStart,
               hypot(location.x - start.x, location.y - start.y) >= Self.holdDragThreshold {
                beginHoldDrag(at: start)
            }
            switch dragTarget {
            case .mouse:
                channel.mouse(.motion, column: cell.column, row: cell.row)
            case .selection:
                if let snapshot = channel.engine.dragSelection(
                    column: cell.column, row: cell.row, surfacePoint: surface
                ) {
                    dragSnapshot = snapshot
                    showHighlight(snapshot, lingering: false)
                }
            case nil:
                break
            }
        case .ended, .cancelled, .failed:
            let target = dragTarget
            dragTarget = nil
            switch target {
            case .mouse:
                channel.mouse(.release, column: cell.column, row: cell.row)
            case .selection:
                channel.engine.endSelection(column: cell.column, row: cell.row)
                if gesture.state == .ended, let snapshot = dragSnapshot {
                    presentSelectionMenu(snapshot)
                } else {
                    clearHighlight()
                    channel.engine.cancelSelection()
                }
            case nil:
                if gesture.state == .ended, let start = holdStart {
                    presentHoldMenu(at: start)
                }
            }
            holdStart = nil
            dragSnapshot = nil
            let tapFailed = tapRecognizer?.state == .failed || tapRecognizer?.state == .cancelled
            tapIgnore.longPressEnded(tapFailed: tapFailed)
            updateTouchMode()
        default:
            break
        }
        needsPaint = true
    }

    /// Finger travel after the hold before it counts as a drag rather than
    /// a hold for the menu.
    private static let holdDragThreshold: CGFloat = 6

    /// A hold that lifts in place marks the held word and opens the edit menu
    /// at it (`holdMenu`). When the held cell is an OSC 8 link, a URL, or a
    /// path, the menu offers Open too. Opening never writes to the host, and a
    /// tap keeps its own behaviour.
    private func presentHoldMenu(at point: CGPoint) {
        let cell = self.cell(at: point)
        let held = channel.engine.heldCell(column: cell.column, row: cell.row)
        heldCell = held
        heldOpenTarget = held.flatMap(openTargetForHeldCell)
        menuSelection = nil
        if let held, Self.copyText(for: held) != nil {
            showHighlight(SSHTerminalSelectionSnapshot(text: held.text, spans: held.spans), lingering: false)
        }
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
    }

    /// A drag that lifts keeps its selection marked and opens the edit menu at
    /// it: Comment, then Copy. Nothing is copied until Copy is chosen.
    private func presentSelectionMenu(_ selection: SSHTerminalSelectionSnapshot) {
        heldCell = nil
        heldOpenTarget = nil
        menuSelection = selection
        showHighlight(selection, lingering: false)
        let bounds = highlightBounds ?? .zero
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(
            identifier: nil, sourcePoint: CGPoint(x: bounds.midX, y: bounds.minY)
        ))
    }

    /// The selection menu's Copy: the same local copy, and its short flash.
    private func copySelection(_ selection: SSHTerminalSelectionSnapshot) {
        channel.copyLocalSelection(selection.text)
        showHighlight(selection, lingering: true)
        needsPaint = true
    }
    /// Copy in the hold menu: the same local copy the double tap makes, never
    /// a remote clipboard write. It copies the text the person sees.
    private func copyHeldWord() {
        guard let held = heldCell, let text = Self.copyText(for: held) else { return }
        channel.copyLocalSelection(text)
        showHighlight(SSHTerminalSelectionSnapshot(text: text, spans: held.spans), lingering: true)
        needsPaint = true
    }

    /// Copy Link: the address an OSC 8 link carries, which the text may not show.
    private func copyHeldLink() {
        guard let held = heldCell, let link = Self.linkText(for: held) else { return }
        channel.copyLocalSelection(link)
    }

    /// What Copy puts on this device's clipboard: the word the cell shows.
    static func copyText(for held: SSHTerminalHeldCell) -> String? {
        held.text.isEmpty ? nil : held.text
    }

    /// What Copy Link puts there: the OSC 8 address the cell carries.
    static func linkText(for held: SSHTerminalHeldCell) -> String? {
        guard let hyperlink = held.hyperlink, !hyperlink.isEmpty else { return nil }
        return hyperlink
    }

    /// The item names the link's site, like Open, so what is copied is visible.
    static func copyLinkTitle(for link: String) -> String {
        guard let host = URL(string: link)?.host, !host.isEmpty else { return "Copy Link" }
        return "Copy Link to \(host)"
    }

    /// Starts the selection, or the mouse press in an app that asked for
    /// mouse input, at the cell where the hold began.
    private func beginHoldDrag(at start: CGPoint) {
        let cell = self.cell(at: start)
        let scale = max(traitCollection.displayScale, 1)
        let surface = CGPoint(x: (start.x - columnOriginX) * scale, y: start.y * scale + CGFloat(historyShiftPixels))
        let target = SSHTerminalDragTarget.resolve(mouseReporting: channel.engine.mouseTracking, selectsText: selectsTextOnce)
        selectsTextOnce = false
        dragTarget = target
        switch target {
        case .mouse:
            resetTextInput()
            channel.mouse(.press, column: cell.column, row: cell.row)
        case .selection:
            channel.engine.beginSelection(column: cell.column, row: cell.row, surfacePoint: surface)
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === historyScroll, !isSyncingHistoryScroll else { return }
        if reconcileScrollAction() {
            requestDisplayLink()
            return
        }
        guard scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating else { return }
        switch channel.engine.scrollAction {
        case .history:
            commitHistoryLead(underFinger: true)
            applyHistoryScrollOffset()
        case .mouseWheel, .alternateKeys:
            consumeAppScrollOffset()
        }
        requestDisplayLink()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard scrollView === historyScroll else { return }
        // The marked cells move with the text; the mark does not.
        dismissSelection()
        // Local history sends nothing, so dictation keeps its document.
        if channel.engine.scrollAction != .history { resetTextInput() }
        appScroll.resetGesture()
        if channel.engine.scrollAction == .history {
            // The grid already follows the finger; the first drag callback
            // moves the scroll view there.
            if leadStartedFollowing != nil { historyDragStart = scrollView.contentOffset.y }
        } else {
            let pan = scrollView.panGestureRecognizer
            let slop = SSHTerminalAppScrollSlop.uncountedTravel(
                panTranslationY: pan.translation(in: scrollView).y,
                firstTouchY: historyScroll.firstTouchY,
                panLocationY: pan.location(in: self).y
            )
            appScroll.lastOffset = scrollView.contentOffset.y + slop
            appScroll.pendingWheelCell = cell(at: pan.location(in: self))
        }
        requestDisplayLink()
        applyFrameRate(scrolling: true)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard scrollView === historyScroll else { return }
        // A pan can end before it moved content (a short nudge, or a flick
        // whose next event is the lift), so no drag callback committed the lead.
        commitHistoryLead(underFinger: false)
        guard !decelerate else { return }
        settleScroll(nearLiveIsLive: true)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard scrollView === historyScroll else { return }
        settleScroll(nearLiveIsLive: false)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === longPress { return false }
        if other === longPress { return false }
        // A sideways swipe is not also a history scroll or an app's wheel
        // events. It only begins when mostly horizontal (`gestureRecognizerShouldBegin`),
        // so a vertical drag still reaches the scroll pan.
        if gestureRecognizer === paneSwipe && other === historyScroll.panGestureRecognizer { return false }
        return true
    }

    /// A sideways swipe starts only when the finger moves mostly sideways, so
    /// the vertical scroll of history keeps its pan.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, pan === paneSwipe else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        return paneTransition.phase == .idle && SSHTerminalPaneSwipe.begins(velocity: pan.velocity(in: self))
    }

    /// The screen's left edge is the back swipe's.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === paneSwipe else { return true }
        return touch.location(in: self).x >= SSHTerminalPaneSwipe.edgeInset
    }

    /// The screen follows the finger, and letting go either shows the pane
    /// that way (a tick, and the slide finishes) or puts the screen back.
    @objc private func paneSwiped(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            // The finger's slop before the pan began is not travel.
            pan.setTranslation(.zero, in: self)
            paneTransition.beginDrag()
        case .changed:
            guard paneTransition.phase == .dragging else { return }
            let travel = pan.translation(in: self).x
            paneTransition.drag(
                translationX: travel,
                neighbour: paneStepping?.neighbour(SSHTerminalPaneSwipe.direction(of: travel)),
                offersNewPane: paneStepping?.canCreatePane() == true
            )
        case .ended:
            guard paneTransition.phase == .dragging else { return }
            let velocity = pan.velocity(in: self)
            let release = SSHTerminalPaneSwipe.release(
                translation: pan.translation(in: self), velocity: velocity,
                canStep: { [weak self] in self?.paneStepping?.neighbour($0) != nil },
                canCreate: paneStepping?.canCreatePane() == true
            )
            switch release {
            case .commit(let step) where paneStepping?.step(step) == true:
                paneTransition.endDrag(committing: step, velocityX: velocity.x)
            case .newPane where paneStepping?.newPane(.right) == true:
                paneTransition.endDragCreatingPane(velocityX: velocity.x)
            case .commit, .newPane, .springBack:
                paneTransition.endDrag(committing: nil, velocityX: velocity.x)
            }
        case .cancelled, .failed:
            paneTransition.endDrag(committing: nil, velocityX: 0)
        default:
            break
        }
    }

    /// Moves `delta` panes along (+1 next, -1 previous) with VoiceOver's
    /// actions or a key: no finger, so the old screen slides off by itself.
    /// False past either end.
    @discardableResult
    func stepPane(_ delta: Int) -> Bool {
        guard !paneTransition.isAwaitingCreation, let stepping = paneStepping, let name = stepping.neighbour(delta)
        else { return false }
        // The slide names the pane first, so the screen keeps the old one until
        // the slide ends; then the session moves, and the slide presents it.
        paneTransition.slide(toward: delta, neighbour: name, target: stepping.target(delta))
        return stepping.step(delta)
    }

    /// Opens a new pane after the shown one with VoiceOver's action or the
    /// switcher's menu item: no finger, so the old screen slides off by itself
    /// and the New Pane card waits. The same owner as a swipe past the last
    /// pane (`SSHTerminalPaneStepping.newPane`), which splits the shown pane
    /// `direction`; false while a switch runs or another pane is being opened.
    @discardableResult
    func createPane(direction: RexSplitDirection = .right) -> Bool {
        guard paneTransition.phase == .idle, let stepping = paneStepping, stepping.newPane(direction) else { return false }
        paneTransition.slideToNewPane()
        return true
    }

    /// Paints `block`'s terminal from now on: the pane a slide ended on, or the
    /// pane the session says it shows. The keyboard's document, the hold, the
    /// highlight, and what the password-prompt check last saw belong to the pane
    /// left, so they start over.
    func present(_ block: String?) {
        let changed = block != channel.presented
        if changed { channel.present(block) }
        // What VoiceOver reads under the terminal, and what a driven run checks
        // against the switcher: the name of the pane actually on the grid. It is
        // set even when the channel already paints that pane (a grid built over a
        // screen that has been on a pane all along).
        paintedPaneName = block.flatMap { block in
            channel.rex?.latest.panes.first { $0.blockID == block }?.name
        }
        accessibilityValue = paintedPaneName
        guard changed else { return }
        dragTarget = nil
        clearHighlight()
        resetTextInput()
        resetSecureEntryGate()
        needsFullPaint = true
        needsPaint = true
        syncHistoryScrollFromEngine()
        requestDisplayLink()
    }

    /// Paints the pane the session shows, when it is not the one on screen. The
    /// one owner of "the pane on screen is the pane typing reaches", for every
    /// switch that has no slide of its own (a pane closed in Rex, a refusal
    /// recovered) and for the end of every slide.
    func presentShownPane() {
        guard let shown = channel.rex?.latest.shown else { return }
        present(shown)
    }

    /// `block`'s screen for the incoming page, when it has one (live, or the
    /// last one its closed lane streamed): the transition puts it over the
    /// pane's card. Nil (and the card alone) when that pane has no screen yet.
    func incomingScreen(for block: String?) -> SSHTerminalPanePreview? {
        guard let block, channel.screenEngine(for: block) != nil else {
            panePreview.detach()
            return nil
        }
        panePreview.adopt(self)
        panePreview.show(block: block, channel: channel)
        return panePreview
    }

    /// The incoming page has a pane's screen to draw, new or another pane's:
    /// it paints on the next tick, which is the first it can (a view outside a
    /// window cannot draw).
    func incomingScreenDidChange() {
        needsPaint = true
        requestDisplayLink()
    }

    /// The swipe is over: the incoming side is not drawn. Its renderer stays for the next swipe.
    func dropIncomingPane() {
        panePreview.detach()
    }

    /// A terminal's picture changed. Repaint for the pane this grid paints and
    /// for the one it is sliding in; a pane it never shows costs nothing.
    private func engineChanged(_ block: String?) {
        guard block == channel.presented || (block != nil && block == panePreview.block) else { return }
        needsPaint = true
        requestDisplayLink()
    }

    private func updatePaneStepping() {
        paneSwipe?.isEnabled = paneStepping != nil
        if paneStepping == nil, paneTransition.phase == .dragging { paneTransition.cancel() }
        // VoiceOver has no swipe to make: the same step is an action.
        accessibilityCustomActions = paneStepping == nil ? nil : [
            UIAccessibilityCustomAction(name: "Next Pane") { [weak self] _ in self?.stepPane(1) ?? false },
            UIAccessibilityCustomAction(name: "Previous Pane") { [weak self] _ in self?.stepPane(-1) ?? false },
            UIAccessibilityCustomAction(name: "New Pane") { [weak self] _ in self?.createPane() ?? false },
        ]
    }

    private func configureHistoryScroll() {
        historyScroll.delegate = self
        historyScroll.alwaysBounceVertical = true
        historyScroll.showsHorizontalScrollIndicator = false
        historyScroll.showsVerticalScrollIndicator = true
        historyScroll.delaysContentTouches = false
        historyScroll.contentInsetAdjustmentBehavior = .never
        historyScroll.backgroundColor = .clear
        historyScroll.isOpaque = false
        historyScroll.keyboardDismissMode = .none
        historyScroll.decelerationRate = .normal
        historyScroll.accessibilityElementsHidden = true
    }

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = self
        let press = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        press.minimumPressDuration = 0.45
        press.allowableMovement = 12
        press.delegate = self
        historyScroll.touchBegan = { [weak self] in
            guard let self else { return }
            self.tapIgnore.touchBegan()
            self.appScroll.cancelQueuedSteps()
        }
        historyScroll.touchMoved = { [weak self] travel in self?.leadHistory(fingerTravel: travel) }
        historyScroll.touchEnded = { [weak self] in self?.endHistoryLead() }
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(paneSwiped(_:)))
        swipe.delegate = self
        swipe.isEnabled = false
        swipe.cancelsTouchesInView = false
        historyScroll.addGestureRecognizer(tap)
        historyScroll.addGestureRecognizer(doubleTap)
        historyScroll.addGestureRecognizer(press)
        historyScroll.addGestureRecognizer(swipe)
        tapRecognizer = tap
        longPress = press
        paneSwipe = swipe
        updateTouchMode()
    }

    private func updateTouchMode() {
        reconcileScrollAction()
        let history = channel.engine.scrollAction == .history
        historyScroll.isScrollEnabled = dragTarget == nil
        historyScroll.showsVerticalScrollIndicator = history && dragTarget == nil
        if history {
            syncHistoryScrollFromEngine()
        } else {
            prepareAppScrollSurface()
            publishFollowState()
        }
    }

    /// Stop a coasting fling and drop an in-flight drag when the remote
    /// changes what a vertical finger move means. Returns true when this
    /// callback must not consume the previous surface's coordinates as finger
    /// travel. The next touch starts fresh.
    @discardableResult
    private func reconcileScrollAction() -> Bool {
        let action = channel.engine.scrollAction
        guard action != appliedScrollAction else { return false }
        isSyncingHistoryScroll = true
        historyScroll.setContentOffset(historyScroll.contentOffset, animated: false)
        isSyncingHistoryScroll = false
        appScroll.resetGesture()
        clearHistoryLead()
        appliedScrollAction = action
        switch action {
        case .history:
            applyEngineHistoryOffset()
        case .mouseWheel, .alternateKeys:
            prepareAppScrollSurface(forceReseed: true)
        }
        // Cancel the pan so UIScrollView cannot write the drag-began offset
        // back on the next move and have that delta consumed in the new mode.
        isSyncingHistoryScroll = true
        let pan = historyScroll.panGestureRecognizer
        pan.isEnabled = false
        pan.isEnabled = true
        isSyncingHistoryScroll = false
        return true
    }

    private func syncHistoryScrollFromEngine() {
        // A lead scrolls the engine off live before the touch is known to be
        // a drag; publishing that would flash Back to Live on a tap.
        guard channel.engine.scrollAction == .history, leadStartedFollowing == nil else { return }
        publishFollowState()
        guard !historyScroll.isDragging, !historyScroll.isDecelerating else { return }
        applyEngineHistoryOffset()
    }

    private var historyMaxOffset: CGFloat {
        max(0, historyScroll.contentSize.height - historyScroll.bounds.height)
    }

    private var historyLastRow: Int {
        let bar = channel.engine.scrollbar
        return max(0, Int(bar.total) - Int(bar.len))
    }

    private func applyEngineHistoryOffset() {
        let height = cellSize.height
        guard height > 0, bounds.height > 0 else { return }
        let bar = channel.engine.scrollbar
        let contentHeight = SSHTerminalHistoryLayout.contentHeight(
            boundsHeight: bounds.height,
            totalRows: Int(bar.total),
            viewportRows: Int(bar.len),
            cellHeight: height
        )
        let maxOffset = max(0, contentHeight - bounds.height)
        // A scroll that stopped between rows stays there while the engine
        // still shows that row; output, Back to Live, or a resize that moved
        // the viewport lands on a whole row.
        let rowOffset = CGFloat(bar.offset) * height
        let current = historyScroll.contentOffset.y
        let target = current >= rowOffset && current < rowOffset + height ? current : rowOffset
        let offsetY = min(max(0, target), maxOffset)
        isSyncingHistoryScroll = true
        historyScroll.contentSize = CGSize(width: bounds.width, height: contentHeight)
        if abs(current - offsetY) > 0.5 {
            historyScroll.contentOffset = CGPoint(x: 0, y: offsetY)
        }
        isSyncingHistoryScroll = false
        let position = SSHTerminalHistoryPosition.resolve(
            offset: offsetY, maxOffset: maxOffset, lastRow: historyLastRow,
            cellHeight: height, scale: traitCollection.displayScale
        )
        let shift = position.row == Int(bar.offset) ? position.shiftPixels : 0
        if shift != historyShiftPixels {
            historyShiftPixels = shift
            needsPaint = true
        }
        applyGridTransform(bounce: 0)
    }

    private func applyHistoryScrollOffset() {
        showHistory(at: historyScroll.contentOffset.y - historyLead, publishFollow: true)
    }

    /// Draws local history with its top at `offset` (scroll view points):
    /// the engine shows the top whole row and the renderer shifts the grid up
    /// by the rest, so a drag glides instead of stepping a row at a time.
    private func showHistory(at offset: CGFloat, publishFollow: Bool) {
        let height = cellSize.height
        guard height > 0 else { return }
        let lastRow = historyLastRow
        let position = SSHTerminalHistoryPosition.resolve(
            offset: offset, maxOffset: historyMaxOffset, lastRow: lastRow,
            cellHeight: height, scale: traitCollection.displayScale
        )
        // scrollToRow rebuilds every row; a move inside one row only shifts.
        if Int(channel.engine.scrollbar.offset) != position.row
            || (position.row == lastRow && !channel.engine.following) {
            channel.engine.scrollToRow(position.row)
        }
        historyShiftPixels = position.shiftPixels
        applyGridTransform(bounce: position.bounce)
        if publishFollow { publishFollowState() }
        needsPaint = true
    }

    /// The rubber band moves the drawn grid; the selection highlight also
    /// follows the sub-row shift the renderer draws.
    private func applyGridTransform(bounce: CGFloat) {
        let shift = CGFloat(historyShiftPixels) / max(traitCollection.displayScale, 1)
        let grid = CGAffineTransform(translationX: 0, y: bounce)
        let selection = CGAffineTransform(translationX: 0, y: bounce - shift)
        if metalHost.transform != grid { metalHost.transform = grid }
        if selectionOverlay.transform != selection { selectionOverlay.transform = selection }
    }

    /// Before UIScrollView's pan starts, local history follows the finger.
    /// Follow state is not published until the touch becomes a drag.
    func leadHistory(fingerTravel: CGFloat) {
        guard channel.engine.scrollAction == .history, appliedScrollAction == .history,
              dragTarget == nil, historyScroll.isScrollEnabled,
              !historyScroll.isDragging, !historyScroll.isDecelerating else { return }
        let lead = SSHTerminalHistoryFingerLead.lead(fingerTravel: fingerTravel)
        if leadStartedFollowing == nil {
            guard lead != 0 else { return }
            leadStartedFollowing = channel.engine.following
        }
        historyLead = lead
        let offset = min(max(0, historyScroll.contentOffset.y - lead), historyMaxOffset)
        showHistory(at: offset, publishFollow: false)
        requestDisplayLink()
    }

    /// A tap, a touch and hold, or a lifted finger puts the grid back where
    /// the scroll view is. The pan's own cancel of these touches is skipped:
    /// that drag keeps the grid where it is.
    func endHistoryLead() {
        let pan = historyScroll.panGestureRecognizer.state
        guard let wasFollowing = leadStartedFollowing, !historyScroll.isDragging,
              pan != .began, pan != .changed else { return }
        leadStartedFollowing = nil
        historyLead = 0
        guard channel.engine.scrollAction == .history else { return }
        if wasFollowing {
            channel.engine.backToLive()
            applyEngineHistoryOffset()
        } else {
            showHistory(at: historyScroll.contentOffset.y, publishFollow: true)
        }
        needsPaint = true
        requestDisplayLink()
    }

    /// The pan took over from the lead: the scroll view moves to where the
    /// grid already is, and from here its offset alone places the grid. On
    /// the pan's first move, `underFinger` puts content where the finger is
    /// now, so the drag continues from under it. When the pan ended without
    /// moving content, the scroll view moves to the lead last drawn.
    private func commitHistoryLead(underFinger: Bool) {
        guard let start = historyDragStart else { return }
        var lead = historyLead
        if underFinger, let firstTouchY = historyScroll.firstTouchY {
            lead = SSHTerminalHistoryFingerLead.lead(
                fingerTravel: historyScroll.panGestureRecognizer.location(in: self).y - firstTouchY
            )
        }
        clearHistoryLead()
        let current = historyScroll.contentOffset.y
        let target = SSHTerminalHistoryFingerLead.dragOffset(
            start: start, current: current, lead: lead, maxOffset: historyMaxOffset
        )
        guard abs(target - current) >= 0.5 else { return }
        isSyncingHistoryScroll = true
        historyScroll.contentOffset = CGPoint(x: 0, y: target)
        isSyncingHistoryScroll = false
    }

    private func clearHistoryLead() {
        historyLead = 0
        leadStartedFollowing = nil
        historyDragStart = nil
    }

    private func consumeAppScrollOffset() {
        let tracking = historyScroll.isTracking || historyScroll.isDragging
        let wheelCell = tracking
            ? cell(at: historyScroll.panGestureRecognizer.location(in: self))
            : nil
        appScroll.consume(
            offset: historyScroll.contentOffset.y,
            cellHeight: cellSize.height,
            action: channel.engine.scrollAction,
            wheelCell: wheelCell
        )
    }

    private func prepareAppScrollSurface(forceReseed: Bool = false) {
        let height = max(bounds.height, 1)
        let contentHeight = height * 16
        let mid = max(0, (contentHeight - height) / 2)
        let dragging = historyScroll.isDragging || historyScroll.isDecelerating
        isSyncingHistoryScroll = true
        historyScroll.contentSize = CGSize(width: bounds.width, height: contentHeight)
        if forceReseed || !dragging {
            if abs(historyScroll.contentOffset.y - mid) > 1 {
                historyScroll.contentOffset = CGPoint(x: 0, y: mid)
            }
            appScroll.reseed(offset: historyScroll.contentOffset.y)
        }
        isSyncingHistoryScroll = false
        clearHistoryLead()
        if historyShiftPixels != 0 {
            historyShiftPixels = 0
            needsPaint = true
        }
        applyGridTransform(bounce: 0)
    }

    private func settleScroll(nearLiveIsLive: Bool) {
        flushPendingAppScroll()
        switch channel.engine.scrollAction {
        case .history:
            settleHistoryScroll(nearLiveIsLive: nearLiveIsLive)
        case .mouseWheel, .alternateKeys:
            prepareAppScrollSurface()
        }
    }

    private func flushPendingAppScroll() {
        let flush = appScroll.takeFlush(action: channel.engine.scrollAction)
        if flush.wheelSteps != 0 {
            let input: SSHTerminalEngine.MouseInput = flush.wheelSteps < 0 ? .wheelUp : .wheelDown
            let n = abs(flush.wheelSteps)
            let target = flush.wheelCell
            let bytes = SSHTerminalScrollCoalescing.encodeRepeated(n) {
                channel.engine.mouse(input, column: target.column, row: target.row)
            }
            _ = channel.send(bytes)
        }
        if flush.altRows != 0 {
            let key: GhosttyKey = flush.altRows < 0 ? GHOSTTY_KEY_ARROW_UP : GHOSTTY_KEY_ARROW_DOWN
            let n = abs(flush.altRows)
            let bytes = SSHTerminalScrollCoalescing.encodeRepeated(n) {
                channel.engine.key(key)
            }
            _ = channel.send(bytes)
        }
    }

    /// `nearLiveIsLive`: a drag released within half a row of the bottom goes
    /// back to live, as it did when history moved in whole rows.
    private func settleHistoryScroll(nearLiveIsLive: Bool) {
        guard channel.engine.scrollAction == .history else { return }
        // Backstop: no lead outlives the gesture that started it.
        clearHistoryLead()
        let nearLive = nearLiveIsLive
            && historyScroll.contentOffset.y > historyMaxOffset - cellSize.height / 2
        if channel.engine.following || nearLive {
            channel.engine.backToLive()
        }
        syncHistoryScrollFromEngine()
        needsPaint = true
    }

    private func publishFollowState() {
        let following = !SSHTerminalFollowChrome.showsBackToLive(
            scrollAction: channel.engine.scrollAction,
            following: channel.engine.following
        )
        guard lastFollow != following else { return }
        lastFollow = following
        followChanged(following)
    }

    private func showHighlight(_ snapshot: SSHTerminalSelectionSnapshot, lingering: Bool) {
        shownSelection = snapshot
        let originX = columnOriginX
        selectionOverlay.spans = snapshot.spans.compactMap { span in
            guard span.row >= 0 else { return nil }
            let x = originX + CGFloat(span.startColumn) * cellSize.width
            let width = CGFloat(span.endColumn - span.startColumn + 1) * cellSize.width
            return CGRect(
                x: x,
                y: CGFloat(span.row) * cellSize.height,
                width: width,
                height: cellSize.height
            )
        }
        selectionOverlay.isHidden = selectionOverlay.spans.isEmpty
        highlightClear?.cancel()
        // Nil while the mark stays (a selection the menu or a comment acts on).
        highlightClear = nil
        guard lingering else { return }
        highlightGeneration &+= 1
        let generation = highlightGeneration
        highlightClear = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, self.highlightGeneration == generation else { return }
            self.clearHighlight()
        }
    }

    /// The marked cells' bounds in the grid's coordinates; nil when none are marked.
    private var highlightBounds: CGRect? {
        guard !selectionOverlay.isHidden, let first = selectionOverlay.spans.first else { return nil }
        let union = selectionOverlay.spans.dropFirst().reduce(first) { $0.union($1) }
        return selectionOverlay.convert(union, to: self)
    }

    private func clearHighlight() {
        highlightClear?.cancel()
        highlightClear = nil
        shownSelection = nil
        selectionOverlay.spans = []
        selectionOverlay.isHidden = true
    }

    /// The keyboard bar's Fill Password key: shown for `host` (`alex@mac-studio`),
    /// hidden for nil. The screen decides when it is offered.
    func setPasswordFill(host: String?) {
        passwordFillHost = host
        keyStrip?.setPasswordFill(host: host)
    }

    /// The bottom bar's buttons on the keyboard bar while it carries them
    /// (`SSHTerminalKeyStripView.showBar`); an empty content leaves the keys.
    func showKeyboardBar(_ content: SSHTerminalKeyStripView.BarContent, buttons: SSHTerminalBarButtons) {
        keyStrip?.showBar(content, buttons: buttons)
    }

    func setKeyActions(_ actions: [SSHTerminalKeyAction]) {
        keyActions = actions
        keyStrip?.setProgramActions(actions)
    }

    private func makeAccessoryBar() -> UIView {
        var colors = ComposerThemeColors.placeholder
        colors.fg = foreground
        colors.bg = barBackgroundColor()
        let strip = SSHTerminalKeyStripView(
            handlers: SSHTerminalKeyStripView.Handlers(
                sendStrokes: { [weak self] strokes in
                    guard let self else { return }
                    self.resetTextInput()
                    self.channel.keys(strokes)
                },
                sendKey: { [weak self] key in self?.accessoryKey(key) },
                sendArrow: { [weak self] key in
                    guard let self, self.isFirstResponder, self.channel.connected,
                          !self.channel.inputClosed else { return false }
                    self.accessoryKey(key)
                    return true
                },
                toggleModifier: { [weak self] modifier in
                    guard let self else { return }
                    self.channel.modifierLatch.toggle(modifier)
                    self.showModifiers()
                },
                modifierArmed: { [weak self] modifier in
                    self?.channel.modifierLatch.isArmed(modifier) ?? false
                },
                pasteTarget: self,
                hideKeyboard: { [weak self] in
                    guard let self else { return }
                    self.keyboardDismissed()
                    _ = self.resignFirstResponder()
                },
                fillPassword: { [weak self] in self?.fillPassword() },
                goBack: { [weak self] in self?.goBack() }
            )
        )
        strip.setPasswordFill(host: passwordFillHost)
        strip.apply(
            actions: keyActions,
            colors: colors,
            foreground: foreground,
            background: barBackgroundColor()
        )
        keyStrip = strip
        return strip
    }

    private func applyKeyStripTheme(background: UIColor) {
        var colors = ComposerThemeColors.placeholder
        colors.fg = foreground
        colors.bg = background
        keyStrip?.apply(
            actions: keyActions,
            colors: colors,
            foreground: foreground,
            background: background
        )
    }

    private func barBackgroundColor() -> UIColor {
        backgroundColor ?? .systemBackground
    }

    /// Option is Meta: Option-b sends Alt with `b`, not the `∫` a Mac layout
    /// puts on that key, so readline and agent TUIs see their Alt bindings.
    /// UIKey has no Shift-only character for an Option chord, so Option-Shift
    /// works for letters only. With another key it sends nothing: guessing
    /// the unshifted key would turn Option-Shift-[ into `ESC [`, the start
    /// of a control sequence.
    private static func hardwareCharacters(_ key: UIKey) -> String? {
        guard key.modifierFlags.contains(.alternate) else { return key.characters }
        return metaCharacters(base: key.charactersIgnoringModifiers, shift: key.modifierFlags.contains(.shift))
    }

    /// With Shift, only a single ASCII letter, uppercased the same in every
    /// locale (a Turkish `i` must stay `I`, not `İ`).
    nonisolated static func metaCharacters(base: String, shift: Bool) -> String? {
        guard shift else { return base }
        guard base.unicodeScalars.count == 1, let scalar = base.unicodeScalars.first,
              scalar.isASCII, scalar.properties.isAlphabetic else { return nil }
        return base.uppercased(with: Locale(identifier: "en_US_POSIX"))
    }

    private static func logicalKey(_ text: String) -> GhosttyKey {
        switch text {
        case "\n", "\r": return GHOSTTY_KEY_ENTER
        case "\t": return GHOSTTY_KEY_TAB
        case " ": return GHOSTTY_KEY_SPACE
        default:
            if let scalar = text.lowercased().unicodeScalars.first, (97...122).contains(scalar.value) {
                return GhosttyKey(rawValue: GHOSTTY_KEY_A.rawValue + scalar.value - 97)
            }
            return GHOSTTY_KEY_UNIDENTIFIED
        }
    }

    private static func physicalKey(_ code: UIKeyboardHIDUsage) -> GhosttyKey? {
        switch code {
        case .keyboardEscape: GHOSTTY_KEY_ESCAPE
        case .keyboardTab: GHOSTTY_KEY_TAB
        case .keyboardReturnOrEnter: GHOSTTY_KEY_ENTER
        case .keyboardDeleteOrBackspace: GHOSTTY_KEY_BACKSPACE
        case .keyboardUpArrow: GHOSTTY_KEY_ARROW_UP
        case .keyboardDownArrow: GHOSTTY_KEY_ARROW_DOWN
        case .keyboardLeftArrow: GHOSTTY_KEY_ARROW_LEFT
        case .keyboardRightArrow: GHOSTTY_KEY_ARROW_RIGHT
        case .keyboardHome: GHOSTTY_KEY_HOME
        case .keyboardEnd: GHOSTTY_KEY_END
        case .keyboardPageUp: GHOSTTY_KEY_PAGE_UP
        case .keyboardPageDown: GHOSTTY_KEY_PAGE_DOWN
        case .keyboardDeleteForward: GHOSTTY_KEY_DELETE
        default: nil
        }
    }

    /// One display-link frame: pending scroll input goes out, the engine is
    /// snapshotted and drawn if it changed.
    func drawFrame() {
        let signposter = SSHTerminalScrollPerf.signposter
        let signpost = signposter.beginInterval("drawFrame")
        defer { signposter.endInterval("drawFrame", signpost) }
        flushPendingAppScroll()
        flushTrackpadArrows()
        // A hold has a one-second deadline even if no more bytes arrive.
        let changes = channel.engine.changeCount
        applyFrameRate(scrolling: isHistoryScrolling)
        // Consume the gate after presentIfNeeded submits, finds nothing
        // to draw, or hits a deterministic encode miss. Transient misses
        // leave needsPaint set so the next tick retries without a new byte.
        updateTouchMode()
        syncHistoryScrollFromEngine()
        if needsPaint || paintedChangeCount != changes || channel.engine.renderHeld {
            if presentIfNeeded() {
                needsPaint = false
                paintedChangeCount = changes
                // Only a frame that was drawn can be the new pane's screen.
                paneTransition.frameDrawn()
            }
        }
        // The incoming side of a swipe is a pane of its own, on its own engine:
        // it draws on this grid's tick so the screen keeps one display link. A
        // layer that was just attached has no drawable yet, so a tick that could
        // not draw it keeps the link alive until one can.
        if panePreview.presentIfNeeded(scale: max(traitCollection.displayScale, 1)) == .waiting {
            needsPaint = true
            requestDisplayLink()
        }
        updateSecureEntry()
    }

    /// One tick of the scroll gesture's measurement (`SSHTerminalScrollMeter`), and
    /// the channel's cue to hold back what is not the pane being scrolled.
    fileprivate func measureScroll(_ link: CADisplayLink) {
        let scrolling = isHistoryScrolling
        channel.isScrollGestureActive = scrolling
        scrollMeter.tick(
            timestamp: link.timestamp, targetTimestamp: link.targetTimestamp, scrolling: scrolling,
            heldBytes: channel.scrollHold.totalHeldBytes,
            mode: SSHTerminalScrollMeter.mode(isRex: channel.rex != nil, command: channel.command),
            path: SSHTerminalScrollMeter.path(channel.engine.scrollAction)
        )
    }

    /// The terminal is out of view or the app inactive: no gesture is running, and
    /// the visit's scroll totals go out.
    private func endScrollVisit() {
        channel.isScrollGestureActive = false
        scrollMeter.takeVisits().forEach { Telemetry.record($0) }
    }

    /// Another pane's picture is not this one's: the check that last saw a
    /// password prompt compares a change count and a cursor row, and those can
    /// collide across two engines, so a present starts it over.
    private func resetSecureEntryGate() {
        securePrompt = nil
        secureOffChanges = nil
        secureCheckedChanges = -1
        secureCheckedRow = -1
        applySecureEntry(false)
    }

    /// Turns the keyboard's secure entry on while the live screen asks for a
    /// secret (`Password:`, `[sudo] password for alex:`). The trait is read when
    /// the keyboard is built, so a change reloads the input views once. The
    /// terminal is asked again only when its output or the cursor's row changed.
    /// The painted snapshot answers when it covers the newest output. When it
    /// does not (a paint bailed: renderer not ready, ring full, no drawable,
    /// scene inactive) and no synchronized update is held, the live screen may
    /// turn secure entry on or keep it latched, so a prompt is not undetected
    /// until some later frame paints. The live screen never counts toward
    /// turning it off: mid-update it can show the cursor parked in another pane,
    /// and the frozen painted line would have kept the latch. Turning off waits
    /// for two painted frames of shell output; a resize, scroll, or recolour is
    /// no vote. History and a hidden cursor leave the state alone.
    /// The keyboard bar shows a lock meanwhile.
    private func updateSecureEntry() {
        guard channel.connected else {
            securePrompt = nil
            secureOffChanges = nil
            applySecureEntry(false)
            return
        }
        let changes = channel.engine.changeCount
        let outputChanges = channel.engine.outputChangeCount
        let row = channel.engine.cursorCell.row
        guard changes != secureCheckedChanges || row != secureCheckedRow else { return }
        // nil is history, a hidden cursor, or a picture no frame has drawn yet,
        // not "no prompt". For the last, the live line stands in unless a
        // synchronized update holds the screen half-drawn. The live read formats
        // one row, and only runs here, after the change gate.
        let painted = channel.engine.cursorLineBeforeCursor
        let fromLive = painted == nil
        guard let line = painted ?? (channel.engine.renderHeld ? nil : channel.engine.liveCursorLineBeforeCursor())
        else { return }
        let latched = securePrompt.map {
            $0.row == row && SSHTerminalPasswordPrompt.trimmingEcho(line).hasPrefix($0.text)
        } ?? false
        if !latched {
            let prompt = SSHTerminalPasswordPrompt.prompt(
                inLineBeforeCursor: line, atShellPrompt: channel.engine.cursorAtPrompt
            )
            if let prompt {
                // Turning it on is immediate: the prompt is on screen now.
                secureCheckedChanges = changes
                secureCheckedRow = row
                securePrompt = SecurePrompt(row: row, text: prompt)
                secureOffChanges = nil
                applySecureEntry(true)
                return
            }
        } else {
            secureCheckedChanges = changes
            secureCheckedRow = row
            secureOffChanges = nil
            applySecureEntry(true)
            return
        }
        // A live read that shows no prompt decides nothing and is not stamped,
        // so the next tick reads again; only painted frames turn it off.
        if fromLive { return }
        secureCheckedChanges = changes
        secureCheckedRow = row
        // Off, after one frame: one more check on a later picture of output
        // decides, so a single half-drawn frame changes nothing, and a layout
        // picture (a resize, a scroll) is no vote at all.
        if let off = secureOffChanges, off != outputChanges {
            secureOffChanges = nil
            securePrompt = nil
            applySecureEntry(false)
        } else {
            secureOffChanges = outputChanges
        }
    }

    /// The prompt secure entry is latched to, read when Fill Password is
    /// tapped. Nil when secure entry is not on.
    func passwordFillPrompt() -> SecurePrompt? {
        secureEntry ? securePrompt : nil
    }

    /// Whether `prompt`, the one latched when Fill Password was tapped, is
    /// still what the cursor sits at on the live screen right now. The secure
    /// entry latch cannot answer this alone: it moves with painted frames,
    /// which stop while the app is inactive (under Face ID) and debounce a
    /// prompt that ends, so the terminal itself is read; and a different
    /// prompt that replaced the first meanwhile (another program, another
    /// pane) is never the one the person confirmed.
    func passwordPromptIsLive(matching prompt: SecurePrompt) -> Bool {
        guard secureEntry, securePrompt == prompt, channel.connected else { return false }
        return channel.engine.isShowingPasswordPrompt(row: prompt.row, text: prompt.text)
    }

    /// Secure entry turned on or off: nothing typed so far may carry over.
    /// What the keyboard typed since the last arrow, paste, or Return is the
    /// document it predicts from and edits dictation revisions against, so a
    /// secret typed at a prompt that ended without Return would stay in it.
    /// The document starts over, composition included, and the keyboard is told.
    /// `reset` keeps guarding the echo of a commit just sent, which is not
    /// typed text.
    private func discardTypedText() {
        var cleared = textInputStorage
        cleared.reset()
        guard cleared != textInputStorage else { return }
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        textInputStorage = cleared
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
    }

    private func applySecureEntry(_ secure: Bool) {
        guard secure != secureEntry else { return }
        secureEntry = secure
        discardTypedText()
        keyStrip?.setSecureInput(secure)
        reloadInputViews()
        secureInputChanged(secure)
    }

    @MainActor private final class DisplayTarget {
        weak var view: SSHTerminalGridView?
        init(_ view: SSHTerminalGridView) { self.view = view }
        @objc func tick(_ link: CADisplayLink) {
            guard let view else { return }
            view.displayLinkTickCount &+= 1
            let generation = view.displayLinkGeneration
            view.measureScroll(link)
            view.drawFrame()
            let still = SSHTerminalDisplayLinkPolicy.resolve(
                hasWindow: view.window != nil,
                sceneActive: view.sceneActive,
                needsFullPaint: view.needsFullPaint,
                pictureChanged: view.needsPaint
                    || view.paintedChangeCount != view.channel.engine.changeCount,
                renderHeld: view.channel.engine.renderHeld,
                scrolling: view.isHistoryScrolling
            )
            if still.running {
                view.applyFrameRate(scrolling: still.highFrameRate)
            } else if view.displayLinkGeneration == generation {
                view.pauseDisplayLink()
            }
        }
    }
}

private extension UIColor {
    convenience init(_ rgb: GhosttyColorRgb) {
        self.init(red: CGFloat(rgb.r) / 255, green: CGFloat(rgb.g) / 255, blue: CGFloat(rgb.b) / 255, alpha: 1)
    }
}
