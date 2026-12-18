import UIKit

/// The home screen with no server, after Continue Without a Computer: on-device
/// dictation into a text the person can edit, copy, share or clear. The text
/// stays on this device across launches, as a draft file
/// (`ComposerDraftStore.localDictationFileURL`).
///
/// A take runs on the shared `VoiceInputManager` under a local composer with no
/// server (`beginLocalComposer`), so it dictates with the person's on-device
/// model (Apple, or Cohere when chosen and installed) and never the server.
/// Its words go in at the cursor, replacing a selection, through the
/// composer's start and stop (`ComposerShared`).
///
/// The bar holds Settings (only the pages that work without a server) and
/// Connect a Computer (the pairing flow as a sheet; a pairing swaps this
/// screen for the server's shell). While the This iPhone experiment is on, Use
/// This iPhone opens its shell, as onboarding's button does. The text shows once its file was read:
/// while the locked device keeps it closed, the text and mic wait, and the
/// read runs again when protected data unlocks or the scene comes forward.
@MainActor
final class LocalHomeViewController: UIViewController, UITextViewDelegate {
    private static let owner = ComposerShared.VoiceInputOwner.localHome
    private static let micDiameter: CGFloat = 76

    /// The local home in its navigation stack, as the app root embeds it.
    static func makeStack(root: AppRootEnvironment) -> UIViewController {
        let stack = RouterNavigationController(rootViewController: LocalHomeViewController(root: root))
        stack.interfaceStyle = { [themeStore = root.themeStore] in themeStore.userInterfaceStyle }
        stack.traitOverrides.appRootEnvironment = root
        return stack
    }

    private let root: AppRootEnvironment
    private let manager: VoiceInputManager

    private let textView = UITextView()
    /// Shown over the empty text: what this screen is, and the way to Pi.
    private let emptyState = PassthroughStackView()
    private let emptyTitle = UILabel()
    private let emptyMessage = UILabel()
    private let emptyConnectButton = UIButton(configuration: .bordered())
    private let emptyDeviceHostButton = UIButton(configuration: .bordered())
    /// Use This iPhone in the bar, shown while its experiment is on.
    private var deviceHostItem: UIBarButtonItem?
    private let micButton = UIButton(configuration: .filled())
    private let statusLabel = UILabel()
    private let copyButton = UIButton(configuration: .plain())
    private let shareButton = UIButton(configuration: .plain())
    private let clearButton = UIButton(configuration: .plain())

    /// This screen's claim on the shared manager.
    private var generation: Int?

    /// The take this screen runs: where its words go, the text before it (put
    /// back when it heard nothing), and what it has filed so far.
    private struct Take {
        let insertion: LocalDictationInsertion
        let originalText: String
        let originalSelection: NSRange
        /// The text before the insertion point plus the separating space, set
        /// by `ComposerShared` while the take runs.
        var prefix: String?
        /// The take's text with its prefix, as last filed (`ComposerShared`'s `setText`).
        var filed: String?
    }

    private var take: Take?
    /// A start, stop or cancel this screen awaits: the take settles only
    /// after it returns, since a stop files its words after the manager idles.
    private var operationsInFlight = 0 { didSet { setNeedsUpdateProperties() } }
    /// Why the last take could not start, until the next tap.
    private var startFailure: String? { didSet { setNeedsUpdateProperties() } }
    private var showsCopied = false { didSet { setNeedsUpdateProperties() } }
    private var copiedReset: Task<Void, Never>?
    private let draftURL: URL
    /// False until the saved text was read: a file the locked device could not
    /// open is never saved over, and nothing can be typed or dictated that the
    /// read would then replace.
    private var draftLoaded = false { didSet { setNeedsUpdateProperties() } }
    private var typingSave: Task<Void, Never>?

    init(
        root: AppRootEnvironment,
        manager: VoiceInputManager = .shared,
        draftURL: URL = ComposerDraftStore.localDictationFileURL()
    ) {
        self.root = root
        self.manager = manager
        self.draftURL = draftURL
        super.init(nibName: nil, bundle: nil)
        traitOverrides.appRootEnvironment = root
        title = String(localized: "Dictation")
        navigationItem.largeTitleDisplayMode = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        buildBar()
        buildHierarchy()
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(retryDraftRead), name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil
        )
        center.addObserver(self, selector: #selector(retryDraftRead), name: UIScene.willEnterForegroundNotification, object: nil)
    }

    /// The device unlocked or the scene came forward: a text the locked device
    /// kept closed can be read now.
    @objc private func retryDraftRead() {
        loadDraftIfNeeded()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        loadDraftIfNeeded()
        claim()
        let manager = manager
        let language = KeyboardLanguageResolver.shared.resolveForTake(responder: nil, in: view.window)
        Task { await manager.prewarm(keyboardLanguage: language, source: "local_home") }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Settings, a sheet, or a pairing's shell: a take keeps what it heard.
        guard take != nil else { return }
        Task { await finishTake() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if typingSave != nil { saveDraft() }
        if take == nil { release() }
    }

    // MARK: Layout

    private func buildBar() {
        let settings = UIBarButtonItem(
            image: UIImage(systemName: "gearshape"),
            primaryAction: UIAction { [weak self] _ in self?.openSettings() }
        )
        settings.accessibilityLabel = String(localized: "Settings")
        settings.accessibilityIdentifier = "localHome.settings"

        let connect = UIBarButtonItem(
            image: UIImage(systemName: "desktopcomputer"),
            primaryAction: UIAction { [weak self] _ in self?.connectComputer() }
        )
        connect.accessibilityLabel = String(localized: "Connect a Computer")
        connect.accessibilityIdentifier = "localHome.connect"
        connect.accessibilityHint = Self.connectHint
        let deviceHost = UIBarButtonItem(
            image: nil,
            primaryAction: UIAction { [weak self] _ in self?.openDeviceHost() }
        )
        deviceHost.accessibilityIdentifier = "localHome.deviceHost"
        deviceHost.accessibilityHint = Self.deviceHostHint
        deviceHostItem = deviceHost
        // The first item sits at the trailing edge.
        navigationItem.rightBarButtonItems = [settings, connect, deviceHost]
    }

    private static let connectHint = String(localized: "Pairs this device with Oppi on your Mac or Linux computer")
    private static let deviceHostHint = String(
        localized: "Opens a local workspace on this device with no computer paired"
    )

    private func buildHierarchy() {
        textView.delegate = self
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.backgroundColor = .clear
        textView.alwaysBounceVertical = true
        textView.keyboardDismissMode = .interactive
        textView.textContainerInset = UIEdgeInsets(top: 16, left: 0, bottom: 16, right: 0)
        textView.accessibilityIdentifier = "localHome.text"
        textView.accessibilityLabel = String(localized: "Dictated text")
        textView.translatesAutoresizingMaskIntoConstraints = false

        configureAction(copyButton, title: String(localized: "Copy"), symbol: "doc.on.doc", identifier: "localHome.copy") {
            $0.copyText()
        }
        configureAction(shareButton, title: String(localized: "Share"), symbol: "square.and.arrow.up", identifier: "localHome.share") {
            $0.shareText()
        }
        configureAction(clearButton, title: String(localized: "Clear"), symbol: "trash", identifier: "localHome.clear") {
            $0.confirmClear()
        }
        let actions = UIStackView(arrangedSubviews: [copyButton, shareButton, clearButton])
        actions.axis = .horizontal
        actions.spacing = 8
        actions.distribution = .fillEqually

        var mic = UIButton.Configuration.filled()
        mic.cornerStyle = .capsule
        mic.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
        micButton.configuration = mic
        micButton.accessibilityIdentifier = "localHome.mic"
        micButton.showsLargeContentViewer = true
        micButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            Task { await self.toggle() }
        }, for: .primaryActionTriggered)

        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        statusLabel.accessibilityIdentifier = "localHome.status"

        // The mic right under the text, the actions as the bottom row.
        let controls = UIStackView(arrangedSubviews: [micButton, statusLabel, actions])
        controls.axis = .vertical
        controls.alignment = .center
        controls.spacing = 12
        controls.setCustomSpacing(16, after: statusLabel)
        controls.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(textView)
        buildEmptyState()
        view.addSubview(controls)
        let readable = view.readableContentGuide
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            textView.leadingAnchor.constraint(equalTo: readable.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: readable.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: controls.topAnchor, constant: -8),

            emptyState.centerXAnchor.constraint(equalTo: textView.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: textView.centerYAnchor),
            emptyState.widthAnchor.constraint(lessThanOrEqualTo: textView.widthAnchor, constant: -32),
            emptyState.heightAnchor.constraint(lessThanOrEqualTo: textView.heightAnchor),

            controls.leadingAnchor.constraint(equalTo: readable.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: readable.trailingAnchor),
            controls.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -12),
            actions.widthAnchor.constraint(lessThanOrEqualTo: controls.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: controls.widthAnchor),
            micButton.widthAnchor.constraint(equalToConstant: Self.micDiameter),
            micButton.heightAnchor.constraint(equalToConstant: Self.micDiameter),
        ])
    }

    /// Over the text view, beside it rather than inside: the text view keeps
    /// its subviews' accessibility elements after they hide.
    private func buildEmptyState() {
        emptyTitle.text = String(localized: "Dictate on this device")
        emptyTitle.font = .preferredFont(forTextStyle: .title3)
        emptyTitle.adjustsFontForContentSizeCategory = true
        emptyTitle.numberOfLines = 0
        emptyTitle.textAlignment = .center
        emptyTitle.accessibilityTraits = .header

        emptyMessage.text = String(
            localized: "Your words stay on this device. Connect a computer to run Pi from here."
        )
        emptyMessage.font = .preferredFont(forTextStyle: .subheadline)
        emptyMessage.adjustsFontForContentSizeCategory = true
        emptyMessage.numberOfLines = 0
        emptyMessage.textAlignment = .center

        var connect = UIButton.Configuration.bordered()
        connect.title = String(localized: "Connect a Computer")
        connect.buttonSize = .medium
        connect.titleLineBreakMode = .byWordWrapping
        emptyConnectButton.configuration = connect
        emptyConnectButton.accessibilityIdentifier = "localHome.empty.connect"
        emptyConnectButton.accessibilityHint = Self.connectHint
        emptyConnectButton.addAction(UIAction { [weak self] _ in self?.connectComputer() }, for: .primaryActionTriggered)

        var deviceHost = UIButton.Configuration.bordered()
        deviceHost.buttonSize = .medium
        deviceHost.titleLineBreakMode = .byWordWrapping
        emptyDeviceHostButton.configuration = deviceHost
        emptyDeviceHostButton.accessibilityIdentifier = "localHome.empty.deviceHost"
        emptyDeviceHostButton.accessibilityHint = Self.deviceHostHint
        emptyDeviceHostButton.addAction(UIAction { [weak self] _ in self?.openDeviceHost() }, for: .primaryActionTriggered)

        emptyState.addArrangedSubview(emptyTitle)
        emptyState.addArrangedSubview(emptyMessage)
        emptyState.addArrangedSubview(emptyConnectButton)
        emptyState.addArrangedSubview(emptyDeviceHostButton)
        emptyState.axis = .vertical
        emptyState.alignment = .center
        emptyState.spacing = 8
        emptyState.setCustomSpacing(16, after: emptyMessage)
        emptyState.accessibilityIdentifier = "localHome.empty"
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyState)
    }

    private func configureAction(
        _ button: UIButton,
        title: String,
        symbol: String,
        identifier: String,
        action: @escaping (LocalHomeViewController) -> Void
    ) {
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.image = UIImage(systemName: symbol)
        configuration.imagePadding = 6
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .subheadline)
            return outgoing
        }
        button.configuration = configuration
        button.accessibilityIdentifier = identifier
        button.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            action(self)
        }, for: .primaryActionTriggered)
    }

    // MARK: Properties

    override func updateProperties() {
        super.updateProperties()
        // Observation tracking re-runs this when the theme or the take changes.
        let colors = ComposerThemeColors(palette: root.themeStore.activeThemeID.palette)
        view.backgroundColor = colors.bg
        navigationController?.navigationBar.tintColor = colors.blue
        emptyTitle.textColor = colors.fg
        emptyMessage.textColor = colors.comment
        emptyConnectButton.configuration?.baseForegroundColor = colors.blue
        applyDeviceHost(colors: colors)
        copyButton.configuration?.baseForegroundColor = colors.blue
        shareButton.configuration?.baseForegroundColor = colors.blue
        // Clear removes the text: the one destructive action, in red.
        clearButton.configuration?.baseForegroundColor = colors.red

        let presentation = ComposerShared.micButtonPresentation(for: manager, owner: Self.owner)
        let busy = presentation.isRecording || presentation.isPreparing || presentation.isProcessing
        applyMic(presentation, colors: colors)

        if busy, let take {
            showLiveTake(take, colors: colors)
        } else if take != nil, operationsInFlight == 0 {
            settleTake(colors: colors)
        } else {
            textView.textColor = colors.fg
            textView.typingAttributes = baseAttributes(colors)
        }
        textView.isEditable = draftLoaded && !busy
        textView.tintColor = colors.blue
        updateTextDependents(busy: busy)
        applyStatus(presentation, colors: colors)
    }

    /// Use This iPhone follows its experiment while the screen is up, as on onboarding.
    private func applyDeviceHost(colors: ComposerThemeColors) {
        let builtIn = root.coordinator.serverStore.builtInServer
        deviceHostItem?.isHidden = builtIn == nil
        emptyDeviceHostButton.isHidden = builtIn == nil
        guard let builtIn else { return }
        let title = String(localized: "Use \(builtIn.name)")
        deviceHostItem?.image = EntityIcon.image(.server(builtIn.id, builtIn.resolvedBadgeIcon), size: 24)
        deviceHostItem?.accessibilityLabel = title
        emptyDeviceHostButton.configuration?.title = title
        emptyDeviceHostButton.configuration?.baseForegroundColor = colors.blue
    }

    /// The empty state and the actions follow the text.
    private func updateTextDependents(busy: Bool) {
        let hasText = !textView.text.isEmpty
        emptyState.isHidden = hasText || !draftLoaded
        for button in [copyButton, shareButton, clearButton] {
            button.isEnabled = hasText && !busy
        }
    }

    /// A filled accent circle at rest, red with a stop glyph while listening,
    /// a spinner while it gets ready or finishes.
    private func applyMic(_ presentation: ComposerShared.MicButtonPresentation, colors: ComposerThemeColors) {
        let fill = presentation.isRecording ? colors.red : colors.blue
        let waits = presentation.isPreparing || presentation.isProcessing
        micButton.configuration?.baseBackgroundColor = fill
        micButton.configuration?.baseForegroundColor = ComposerColorContrast.foreground(for: fill, fg: colors.fg, bg: colors.bg)
        micButton.configuration?.image = UIImage(systemName: presentation.isRecording ? "stop.fill" : "mic.fill")
        micButton.configuration?.showsActivityIndicator = waits
        micButton.isEnabled = presentation.isEnabled && draftLoaded
        micButton.accessibilityLabel = Self.micLabel(presentation)
        micButton.accessibilityValue = presentation.accessibilityValue
        micButton.largeContentTitle = micButton.accessibilityLabel
    }

    private static func micLabel(_ presentation: ComposerShared.MicButtonPresentation) -> String {
        if presentation.isProcessing { return String(localized: "Finishing dictation") }
        if presentation.isRecording { return String(localized: "Stop dictation") }
        if presentation.isPreparing { return String(localized: "Cancel dictation") }
        return String(localized: "Start dictation")
    }

    private func applyStatus(_ presentation: ComposerShared.MicButtonPresentation, colors: ComposerThemeColors) {
        let failure = ComposerShared.captureFailure(manager, owner: Self.owner)?.message ?? startFailure
        let status: String
        var color = colors.comment
        if !draftLoaded {
            status = String(localized: "Unlock to open your text.")
        } else if presentation.isPreparing {
            status = String(localized: "Getting ready…")
        } else if presentation.isRecording {
            status = String(localized: "Listening. Tap to stop.")
            color = colors.fg
        } else if presentation.isProcessing {
            status = String(localized: "Finishing…")
        } else if let failure {
            status = failure
            color = colors.red
        } else if showsCopied {
            status = String(localized: "Copied")
            color = colors.green
        } else if presentation.isBlockedByOtherOwner {
            status = String(localized: "Another screen is dictating.")
        } else {
            let engine = SettingsVoiceViewController.dictatingEngineName(serverDictation: false)
            status = String(localized: "Tap to dictate on this device with \(engine).")
        }
        statusLabel.text = status
        statusLabel.textColor = color
    }

    // MARK: Text

    private func baseAttributes(_ colors: ComposerThemeColors) -> [NSAttributedString.Key: Any] {
        [.font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: colors.fg]
    }

    /// Shows `text` with the cursor at `cursor` (UTF-16), the take's draft
    /// words painted as the composer paints them.
    private func render(
        _ text: String,
        cursor: Int,
        draft: (range: NSRange, paint: ComposerShared.DraftPaint)? = nil,
        colors: ComposerThemeColors? = nil
    ) {
        let colors = colors ?? ComposerThemeColors(palette: root.themeStore.activeThemeID.palette)
        let attributes = baseAttributes(colors)
        let shown = NSMutableAttributedString(string: text, attributes: attributes)
        if let draft, draft.range.length > 0, NSMaxRange(draft.range) <= shown.length {
            shown.addAttributes([
                .foregroundColor: draft.paint.foregroundColor(colors),
                .backgroundColor: draft.paint.backgroundColor(colors),
            ], range: draft.range)
        }
        if textView.attributedText != shown {
            textView.attributedText = shown
        }
        textView.typingAttributes = attributes
        let location = min(max(0, cursor), shown.length)
        textView.selectedRange = NSRange(location: location, length: 0)
        textView.scrollRangeToVisible(textView.selectedRange)
    }

    private func showLiveTake(_ take: Take, colors: ComposerThemeColors) {
        _ = manager.transcriptPresentationRevision
        let transcript = manager.currentTranscript
        guard let prefix = take.prefix, !transcript.isEmpty else { return }
        let taken = prefix + transcript
        let paint = ComposerShared.draftPaint(manager: manager, owner: Self.owner, currentText: taken)
        let takenLength = (taken as NSString).length
        let draftLength = min(paint.suffixLength, takenLength)
        render(
            take.insertion.joined(taken),
            cursor: takenLength,
            draft: (NSRange(location: takenLength - draftLength, length: draftLength), paint),
            colors: colors
        )
    }

    /// The take ended: its last filed text stays, or the text before it when
    /// it heard nothing.
    private func settleTake(colors: ComposerThemeColors) {
        guard let take else { return }
        self.take = nil
        if let filed = take.filed {
            render(take.insertion.joined(filed), cursor: (filed as NSString).length, colors: colors)
        } else {
            render(take.originalText, cursor: take.originalSelection.location, colors: colors)
            textView.selectedRange = take.originalSelection
        }
        saveDraft()
        if viewIfLoaded?.window == nil { release() }
    }

    private func loadDraftIfNeeded() {
        guard !draftLoaded, let draft = try? ComposerDraftStore.localDictation(at: draftURL) else { return }
        draftLoaded = true
        render(draft, cursor: (draft as NSString).length)
        setNeedsUpdateProperties()
    }

    private func saveDraft() {
        typingSave?.cancel()
        typingSave = nil
        guard draftLoaded else { return }
        try? ComposerDraftStore.saveLocalDictation(textView.text, at: draftURL)
    }

    func textViewDidChange(_ textView: UITextView) {
        updateTextDependents(busy: false)
        // Typing saves once it pauses.
        typingSave?.cancel()
        typingSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.saveDraft()
        }
    }

    // MARK: Dictation

    /// Claims the shared manager for this screen, with no server.
    private func claim() {
        manager.loadPreferences()
        if let generation, manager.composerGeneration == generation { return }
        generation = manager.beginLocalComposer()
        manager.setPlaybackInterrupter(nil)
    }

    private func release() {
        guard let generation else { return }
        manager.endComposer(generation: generation)
        self.generation = nil
    }

    private func toggle() async {
        guard ComposerShared.canControlVoiceInput(manager, owner: Self.owner) else { return }
        operationsInFlight += 1
        defer { operationsInFlight -= 1 }
        switch ComposerShared.micTapAction(for: manager.state) {
        case .start: await start()
        case .stop: await stop()
        case .cancelPreparing: await cancel()
        case .ignore: break
        }
    }

    private func start() async {
        startFailure = nil
        showsCopied = false
        claim()
        let text = textView.text ?? ""
        let selection = textView.selectedRange
        let insertion = LocalDictationInsertion(text: text, selection: selection)
        take = Take(insertion: insertion, originalText: text, originalSelection: selection)
        let language = KeyboardLanguageResolver.shared.resolveForTake(responder: textView)
        textView.resignFirstResponder()
        do {
            try await ComposerShared.startVoiceInput(
                manager: manager,
                keyboardLanguage: language,
                owner: Self.owner,
                baseText: insertion.before,
                getText: { [weak self] in self?.take?.filed ?? insertion.before },
                setText: { [weak self] in self?.file($0) },
                setTextBeforeRecording: { [weak self] in self?.take?.prefix = $0 },
                setSuppressKeyboard: { _ in },
                getFocusRequestID: { 0 },
                setFocusRequestID: { _ in }
            )
        } catch is CancellationError {
            // Cancelled while starting: the take settles with nothing filed.
        } catch {
            startFailure = error.localizedDescription
        }
    }

    private func stop() async {
        await ComposerShared.stopVoiceInput(
            manager: manager,
            setText: { [weak self] in self?.file($0) },
            getTextBeforeRecording: { [weak self] in self?.take?.prefix },
            setTextBeforeRecording: { [weak self] in self?.take?.prefix = $0 }
        )
    }

    private func cancel() async {
        await ComposerShared.cancelVoiceInput(
            manager: manager,
            setTextBeforeRecording: { [weak self] in self?.take?.prefix = $0 },
            setSuppressKeyboard: { _ in }
        )
    }

    /// Leaving the screen: a listening take stops and keeps its words, one
    /// still starting is cancelled.
    private func finishTake() async {
        guard ComposerShared.ownsVoiceInput(manager, owner: Self.owner) else { return }
        operationsInFlight += 1
        defer { operationsInFlight -= 1 }
        switch ComposerShared.micTapAction(for: manager.state) {
        case .stop: await stop()
        case .cancelPreparing: await cancel()
        case .start, .ignore: break
        }
    }

    /// The take's text with its prefix, from `ComposerShared` (stop, or a take
    /// that finished or was interrupted on its own).
    private func file(_ taken: String) {
        // A take that heard nothing hands back the text before the cursor.
        guard var take, taken != take.insertion.before else { return }
        take.filed = taken
        self.take = take
        render(take.insertion.joined(taken), cursor: (taken as NSString).length)
        saveDraft()
    }

    // MARK: Actions

    private func copyText() {
        guard !textView.text.isEmpty else { return }
        UIPasteboard.general.string = textView.text
        startFailure = nil
        showsCopied = true
        copiedReset?.cancel()
        copiedReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.showsCopied = false
        }
    }

    private func shareText() {
        guard !textView.text.isEmpty else { return }
        FileSharePresenter.share(text: textView.text, from: self, sourceItem: shareButton)
    }

    private func confirmClear() {
        Confirmation(
            title: String(localized: "Clear Dictation?"),
            message: String(localized: "This removes the text from this device."),
            actionTitle: String(localized: "Clear"),
            actionIdentifier: "localHome.clear.confirm",
            cancelIdentifier: "localHome.clear.cancel"
        ).present(from: self, anchor: clearButton) { [weak self] in
            guard let self else { return }
            render("", cursor: 0)
            saveDraft()
            startFailure = nil
            setNeedsUpdateProperties()
        }
    }

    private func openSettings() {
        Router.push(SettingsRootViewController(root: root, isLocal: true), from: self)
    }

    private func openDeviceHost() {
        root.navigation.openDeviceHost(coordinator: root.coordinator)
    }

    private func connectComputer() {
        Router.present(
            OnboardingViewController(root: root, mode: .addServer),
            presentation: .sheet,
            from: self,
            theme: root.themeStore,
            onDismiss: { [root] in
                // A first pairing opened the shell under the sheet. Guide its
                // first workspace as onboarding does, once the sheet is gone:
                // presented earlier, it would stack on the sheet and close with it.
                guard !root.navigation.app.showOnboarding else { return }
                root.navigation.shouldGuideWorkspaceCreation = true
            }
        )
    }
}

/// A stack whose own area lets touches through to the text view under it;
/// only its controls take them.
private final class PassthroughStackView: UIStackView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}
