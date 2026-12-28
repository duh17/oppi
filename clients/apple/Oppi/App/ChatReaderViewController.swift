import UIKit

/// The shell's `.chatReader` route: a full-screen reader pushed from a chat's
/// timeline, an extension drawer, or another reader, at narrow width. At
/// regular width this same screen mounts as an attached leaf's panel root
/// instead (`Hosting.panel`), so the reader and document viewers, and the
/// jobs/subagents drawers' full-screen button, go through the one container
/// every other top-bar destination uses, beside the chat rather than over it.
///
/// The payload lives in `ChatReaderPayloadStore`, never in the route; this
/// screen keeps the first one it resolves, so a later eviction cannot blank a
/// reader that is on screen. The payload's content picks the page: a document
/// or image in its own reader chrome, the audio player, video, Now Playing, or
/// an extension surface. Every page draws its own Back, so the stack's bar is
/// hidden while a page shows.
///
/// A reader shows content from its origin chat, so it follows that chat's lock:
/// while the lock is engaged the cover replaces the page and nothing of the
/// content stays mounted, and unlocking (which authorizes the scope) builds the
/// page again. A reader with content but no origin cannot be checked and stays
/// covered, with Close, while any lock exists.
@MainActor
final class ChatReaderViewController: UIViewController, NavigationBarHiding {
    /// How this reader was mounted, which decides how it leaves and how a
    /// reader opened from inside it joins the screen.
    enum Hosting {
        /// Pushed on the shell's own stack (the default, and every width
        /// below regular): leaving pops it off that stack, and a nested open
        /// joins `SceneNavigation`'s own route list, like this reader's own
        /// push.
        case pushedRoute
        /// Hosted as an attached leaf's panel root (regular width): there is
        /// nothing to pop, so leaving asks the owner to close the panel
        /// instead, and a nested open pushes locally within the panel's own
        /// navigation stack, the way the Files panel's own document pushes
        /// already do.
        case panel(onClose: @MainActor () -> Void)
        /// A reader opened from a panel reader, pushed on the panel's own
        /// stack: leaving pops it, and its own nested opens stay in the
        /// panel too rather than escaping onto the shell's stack.
        case panelPage

        var staysInPanel: Bool {
            if case .pushedRoute = self { return false }
            return true
        }
    }

    let target: ChatReaderNavTarget

    private enum Shown: Equatable {
        case unavailable
        case closeCover
        case lockCover(ScopedLockTarget)
        case page
    }

    private let store: ChatReaderPayloadStore
    private let navigation: SceneNavigation
    private let hosting: Hosting
    /// What serves a live document on this reader's server. The app root answers
    /// by default; a caller that already holds a connection (and a test) can hand
    /// one in.
    private let editBackendOverride: (@MainActor (DocumentEditSubject) -> DocumentEditOwner.Backend?)?
    private let payloadHolder = ChatReaderPayloadHolder()
    private var shown: Shown?
    private var cover: ScopedLockCoverViewController?
    /// The mounted page; nil while a cover or the unavailable state shows.
    private(set) var page: UIViewController?
    /// The mounted reader's edit entry, when the payload names a live document.
    private var editOwner: DocumentEditOwner?

    init(
        target: ChatReaderNavTarget,
        store: ChatReaderPayloadStore,
        navigation: SceneNavigation,
        editBackend: (@MainActor (DocumentEditSubject) -> DocumentEditOwner.Backend?)? = nil,
        hosting: Hosting = .pushedRoute
    ) {
        self.target = target
        self.store = store
        self.navigation = navigation
        self.hosting = hosting
        editBackendOverride = editBackend
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
    }

    convenience init(target: ChatReaderNavTarget, root: AppRootEnvironment) {
        self.init(target: target, store: root.chatReaderPayloadStore, navigation: root.navigation)
        traitOverrides.appRootEnvironment = root
    }

    /// An attached leaf's panel root: a timeline-opened reader at regular
    /// width. `onClose` closes the panel the same way its own Close control
    /// does.
    convenience init(
        target: ChatReaderNavTarget,
        store: ChatReaderPayloadStore,
        navigation: SceneNavigation,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.init(target: target, store: store, navigation: navigation, hosting: .panel(onClose: onClose))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The pages bring their own Back; a cover or the unavailable message
    /// needs the stack's. The stack's delegate asks before the reader is
    /// laid out, so the answer builds the content first.
    var hidesNavigationBar: Bool {
        loadViewIfNeeded()
        return shown == .page
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        updateContent()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setToolbarHidden(true, animated: animated)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        releasePayloadIfLeft()
        // Back reports the pop to app navigation just after UIKit reports the
        // disappearance, so look again once that has run.
        if isMovingFromParent {
            Task { @MainActor [weak self] in self?.releasePayloadIfLeft() }
        }
    }

    /// A reader still on the stack (covered by a nested one, or rebuilt by a
    /// stack/split swap) keeps its payload.
    private func releasePayloadIfLeft() {
        if !navigation.containsChatReader(target) {
            store.remove(target)
        }
    }

    override func updateProperties() {
        super.updateProperties()
        updateContent()
        editOwner?.updateReaderNote(
            in: page?.viewIfLoaded,
            themeID: AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID(),
            showsEdits: false
        )
    }

    // MARK: Content

    private func updateContent() {
        let palette = (AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()).palette
        view.backgroundColor = palette.ui.bg

        let locks = ScopedLockService.shared
        let payload = payloadHolder.resolve(from: store, target: target)
        let next: Shown
        if let payload {
            if let captured = payload.lockOrigin {
                // The origin chat's workspace is read live: its session can move
                // into a locked workspace while this reader is under another screen.
                let origin = locks.current(captured)
                next = locks.isLocked(origin) ? .lockCover(origin) : .page
            } else {
                next = locks.mayLockUnknownScope ? .closeCover : .page
            }
        } else {
            next = .unavailable
        }
        show(next, payload: payload)
    }

    private func show(_ next: Shown, payload: ChatReaderPayload?) {
        guard shown != next else { return }
        shown = next
        removePage()
        removeCover()
        contentUnavailableConfiguration = nil

        switch next {
        case .page:
            title = payload?.tabTitle
            if let payload { mountPage(for: payload) }
        case .lockCover(let origin):
            title = nil
            mountCover(ScopedLockCoverViewController(target: origin, title: String(localized: "Reader")))
        case .closeCover:
            title = nil
            mountCover(ScopedLockCoverViewController(
                title: String(localized: "Reader"),
                closeTitle: String(localized: "Close"),
                onClose: { [weak self] in self?.leave() }
            ))
        case .unavailable:
            title = nil
            let palette = (AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()).palette
            contentUnavailableConfiguration = UIContentUnavailableConfiguration.loadState(
                .empty(
                    title: String(localized: "Unable to Open"),
                    systemImage: "doc",
                    message: String(localized: "This reader is no longer available.")
                ),
                palette: palette,
                background: palette.ui.bg
            )
        }
        // The stack's delegate applies the bar as this reader comes forward;
        // a lock or unlock that swaps the page and a cover while it is in
        // front, or the first content built as it is pushed, asks here.
        navigationController?.updateNavigationBar(for: self, animated: false)
    }

    private func leave() {
        switch hosting {
        case .pushedRoute, .panelPage: Router.finish(self)
        case .panel(let onClose): onClose()
        }
    }

    // MARK: Pages

    private func mountPage(for payload: ChatReaderPayload) {
        let openNested: (ChatReaderPayload) -> Void = { [weak self] nested in
            guard let self else { return }
            let stamped = nested.inheritingDestination(from: payload)
            let target = store.store(stamped, retaining: navigation.containsChatReader)
            if hosting.staysInPanel {
                // Pushes within the panel's own navigation stack, as the
                // Files panel's document pushes already do: no app-route
                // bookkeeping, since the column's own open/closed state is
                // already the source of truth for whether this is on screen.
                // Each reader holds its payload once resolved, so the store
                // keeps only what the shell's stack still names.
                let nestedReader = ChatReaderViewController(
                    target: target, store: store, navigation: navigation,
                    editBackend: editBackendOverride, hosting: .panelPage
                )
                Router.push(nestedReader, from: self)
            } else {
                // Joins `SceneNavigation`'s own route list, exactly as this
                // reader's own push did, so the nested reader survives a
                // backgrounding or a stack/split swap the same way.
                navigation.open(.page(.chatReader(target)))
            }
        }
        let back: @MainActor @Sendable () -> Void = { [weak self] in self?.leave() }

        let mounted: UIViewController
        // Every page reaches from the top of the screen to its sides and lays
        // out inside its own safe area. Image and video pages stop at the
        // bottom safe-area edge; the rest, documents included, scroll under
        // the home indicator, as the full-screen reader does presented.
        var stopsAtSafeBottom = false
        var routesNestedOpens = false
        switch payload.kind {
        case .document(let content, let reviewCommentSelectionContext):
            let reader = FullScreenCodeViewController(
                content: content,
                presentationMode: .embedded(onDismiss: back),
                reviewCommentSelectionContext: reviewCommentSelectionContext,
                addToChatDestination: payload.destination
            )
            if let owner = makeEditOwner(
                subject: payload.editSubject,
                reader: reader,
                content: content
            ) {
                Task { [weak self, weak reader] in
                    _ = await owner.read()
                    guard let self, let reader else { return }
                    applyEditEntry(to: reader)
                }
            }
            mounted = reader
            routesNestedOpens = true
        case .image(let image):
            mounted = Self.embeddedNavigation(
                FullScreenImageViewController(
                    image: image,
                    presentationMode: .embedded(onDismiss: back),
                    addToChatDestination: payload.destination
                )
            )
            stopsAtSafeBottom = true
            routesNestedOpens = true
        case .imageData(let data, let mimeType):
            mounted = Self.embeddedNavigation(
                FullScreenImageDataPreviewViewController(
                    data: data,
                    mimeType: mimeType,
                    title: "Preview",
                    presentationMode: .embedded(onDismiss: back),
                    addToChatDestination: payload.destination
                )
            )
            stopsAtSafeBottom = true
            routesNestedOpens = true
        case .audioLyrics(let spec):
            mounted = AudioLyricsPlayerViewController(configuration: .init(
                title: spec.title,
                trackLabel: spec.trackLabel,
                artwork: spec.artwork,
                lyrics: spec.lyrics,
                itemID: spec.itemID,
                audioPlayer: spec.audioPlayer,
                play: spec.play,
                openFile: spec.openFile,
                shareFileData: spec.shareFileData,
                autoplayOnAppear: spec.autoplayOnAppear,
                showsCloseButton: false,
                usesNavigationBackButton: true,
                timedText: spec.timedText,
                sidecarLoader: spec.sidecarLoader,
                dismiss: { back() }
            ))
        case .video(let spec):
            mounted = ChatReaderVideoPageViewController(content: spec, onLeave: { back() })
            stopsAtSafeBottom = true
        case .nowPlaying(let audioPlayer):
            mounted = InAppNowPlayingPlayerViewController(audioPlayer: audioPlayer, onLeave: { back() })
        case .extensionNative(let spec):
            mounted = ExtensionNativeSurfaceDetailViewController(
                surface: spec.surface,
                identifierSuffix: spec.identifierSuffix,
                title: spec.title,
                subtitle: spec.subtitle,
                linkContext: spec.linkContext,
                onOpenURL: spec.onOpenURL,
                sessionMenu: spec.sessionMenu,
                liveSurface: spec.liveSurface,
                onLeave: { back() }
            )
        }

        addChild(mounted)
        mounted.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(mounted.view)
        // Side to side, so the reader's own side rail (the Duo's) sits at the
        // screen's edge.
        let bottom = stopsAtSafeBottom ? view.safeAreaLayoutGuide.bottomAnchor : view.bottomAnchor
        NSLayoutConstraint.activate([
            mounted.view.topAnchor.constraint(equalTo: view.topAnchor),
            mounted.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            mounted.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            mounted.view.bottomAnchor.constraint(equalTo: bottom),
        ])
        mounted.didMove(toParent: self)
        page = mounted

        // Nested readers and wiki/file links open above this one, so Back
        // returns here. Pages with no document or image to link from keep the
        // default presentation.
        if routesNestedOpens {
            ChatReaderOpenLookup.install(openNested, on: view)
            ChatReaderLinkIntercept.install({ [weak self] request in
                self?.openLinkedFile(request, payload: payload) ?? false
            }, on: view)
        }
    }

    /// The image viewers draw their bar in a navigation controller of their
    /// own, which pops nothing.
    private static func embeddedNavigation(_ viewer: UIViewController) -> UINavigationController {
        let navigation = UINavigationController(rootViewController: viewer)
        navigation.interactivePopGestureRecognizer?.isEnabled = false
        return navigation
    }

    /// The reader's edit entry, through the one owner: the pencil opens our
    /// editor on the live file the payload names, and the "…" holds Edit with
    /// Session when the origin chat offered one. A reader whose payload names no
    /// document keeps the bar it had.
    private func makeEditOwner(
        subject: DocumentEditSubject?,
        reader: FullScreenCodeViewController,
        content: FullScreenCodeContent
    ) -> DocumentEditOwner? {
        guard let subject, subject != .snapshot else { return nil }
        // The preview reads the edited text's references where the reader did.
        let filePath = content.filePath
        let resourceAccess = content.resourceAccess
        let owner = DocumentEditOwner(
            subject: subject,
            serverId: { [weak self] in self?.payloadLockOrigin?.serverId },
            backend: { [weak self] in
                guard let self else { return nil }
                if let override = editBackendOverride { return override(subject) }
                guard let serverId = payloadLockOrigin?.serverId,
                      let connection = AppRootEnvironment.near(self)?.coordinator.connection(for: serverId)
                else { return nil }
                return .make(for: subject, current: { connection.apiClient })
            },
            handlers: .init(
                makePreview: { text in
                    FullScreenCodeViewController(
                        content: .fromText(text, filePath: filePath, resourceAccess: resourceAccess),
                        presentationMode: .contentOnly()
                    )
                }
            ),
            onChange: { [weak self, weak reader] in
                guard let self, let reader else { return }
                applyEditEntry(to: reader)
            }
        )
        editOwner = owner
        return owner
    }

    /// The reader's bar and the editor that belongs over it, from the owner's
    /// current answer. Called on every owner change and after the owner's read:
    /// a successful read changes nothing the owner reports, so its bar items
    /// would otherwise never reach the reader.
    private func applyEditEntry(to reader: FullScreenCodeViewController) {
        reader.setHostBar(offers: editOwner?.readerOffers ?? [:], menu: [])
        editOwner?.updateEditorPage(
            palette: (AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()).palette,
            checkoutSubtitle: nil
        )
        editOwner?.presentEditorIfNeeded(from: self)
        setNeedsUpdateProperties()
    }

    private var payloadLockOrigin: ScopedLockTarget? {
        payloadHolder.resolve(from: store, target: target)?.lockOrigin
    }

    private func removePage() {
        ChatReaderOpenLookup.install(nil, on: view)
        ChatReaderLinkIntercept.install(nil, on: view)
        // Closing through the owner hands the buffer back and takes the editor
        // down with it; dropping the owner alone would leave the page up over a
        // detached session.
        editOwner?.endEditing()
        editOwner = nil
        guard let page else { return }
        page.willMove(toParent: nil)
        page.view.removeFromSuperview()
        page.removeFromParent()
        self.page = nil
    }

    private func mountCover(_ cover: ScopedLockCoverViewController) {
        addChild(cover)
        cover.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(cover.view)
        NSLayoutConstraint.activate([
            cover.view.topAnchor.constraint(equalTo: view.topAnchor),
            cover.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            cover.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            cover.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        cover.didMove(toParent: self)
        self.cover = cover
    }

    private func removeCover() {
        guard let cover else { return }
        cover.willMove(toParent: nil)
        cover.view.removeFromSuperview()
        cover.removeFromParent()
        self.cover = nil
    }

    // MARK: Links

    /// Opens a wiki or file link from the reader on its own page. Link routing
    /// reads the payload's identity, never whichever chat is active when the
    /// link is tapped.
    private func openLinkedFile(_ request: AppOpenRequest?, payload: ChatReaderPayload) -> Bool {
        let identity = Self.documentIdentity(payload)
        switch request {
        case .resourceReference(let reference), .sessionFile(let reference):
            if AppRootEnvironment.near(self)?.opener.asksServer(what: reference) == true { return false }
        default: break
        }
        guard let file = ChatReaderLinkedFileRouting.target(
            for: request,
            serverID: identity.serverID,
            workspaceID: identity.workspaceID,
            sessionID: identity.sessionID,
            workspaceRuntime: identity.workspaceRuntime
        ) else {
            return false
        }
        navigation.open(.page(.linkedFile(file)))
        return true
    }

    /// The source identity the pushed reader was built with.
    private static func documentIdentity(_ payload: ChatReaderPayload) -> MarkdownResourceAccess.Identity {
        guard case .document(let content, _) = payload.kind else { return MarkdownResourceAccess.Identity() }
        return content.resourceAccess.identity
    }
}

/// A video in the reader: the system player under a Back control and the back
/// swipe, since the player draws no Back of its own.
@MainActor
private final class ChatReaderVideoPageViewController: UIViewController {
    private let content: ChatReaderVideoContent
    private let onLeave: @MainActor () -> Void
    private let player = AuthenticatedMediaPlayerViewController()
    private let backButton = UIButton(configuration: .plain())
    private var backSwipe: HorizontalBackSwipeGestureInstaller?

    init(content: ChatReaderVideoContent, onLeave: @escaping @MainActor () -> Void) {
        self.content = content
        self.onLeave = onLeave
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        player.configure(
            source: content.source,
            autoplay: true,
            telemetrySource: content.telemetrySource,
            telemetrySessionId: content.telemetrySessionId,
            startedNs: content.startedNs
        )
        addChild(player)
        player.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(player.view)
        player.didMove(toParent: self)

        backButton.accessibilityLabel = String(localized: "Back")
        backButton.accessibilityIdentifier = "fullscreen-video.back"
        backButton.addAction(UIAction { [weak self] _ in self?.onLeave() }, for: .primaryActionTriggered)
        backButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backButton)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            player.view.topAnchor.constraint(equalTo: view.topAnchor),
            player.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            player.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            player.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            backButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
            backButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 12),
            backButton.widthAnchor.constraint(equalToConstant: 44),
            backButton.heightAnchor.constraint(equalToConstant: 44),
        ])

        let installer = HorizontalBackSwipeGestureInstaller { [weak self] in self?.onLeave() }
        installer.install(on: view)
        backSwipe = installer
    }

    override func updateProperties() {
        super.updateProperties()
        let palette = (AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()).palette
        view.backgroundColor = palette.ui.bg
        var back = backButton.configuration ?? .plain()
        back.image = UIImage.scaledSymbol("chevron.backward", style: .body, weight: .semibold)
        back.baseForegroundColor = palette.ui.cyan
        back.background.backgroundColor = palette.ui.bgHighlight.withAlphaComponent(0.9)
        back.background.cornerRadius = 22
        back.contentInsets = .zero
        backButton.configuration = back
    }
}

extension ChatReaderViewController: LockedPage {
    var pageLock: ScopedLockTarget? { payloadHolder.resolve(from: store, target: target)?.lockOrigin.map(ScopedLockService.shared.current) }
}
