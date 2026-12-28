import UIKit

/// The shell's `.session` route: the session's lock gate, its server's
/// connection, then the chat. While the session is locked it shows the lock
/// cover and no chat runs, so nothing of the session loads; unlocking builds
/// a new `ChatViewController` (`heldChat` is the exception). "Connecting…" shows until the server is ready.
/// The chat writes its bar items to this screen's navigation item, and its
/// Back and `finish()` close this screen.
///
/// Only this builds a `ChatViewController`, which has no lock of its own
/// (`scripts/uikit-structure-guard.ts`): whatever opens a chat opens this.
@MainActor
final class ChatRouteViewController: UIViewController {
    let target: WorkspaceSessionNavTarget

    private enum Content: Equatable {
        case lockCover
        case connecting
        case chat
    }

    private let root: AppRootEnvironment
    /// The navigation its chat reports to.
    private let navigation: SceneNavigation
    /// What the first chat starts with in its composer, which keeps it as a draft from then on.
    private var opening: (text: String, files: [PendingFileReference])
    private(set) var chat: ChatViewController?
    /// The chat under a lock while something is being written in a sheet of its own or in the panel beside it: that
    /// would end with this chat, and leads back to it. The unlock shows this one again.
    private var heldChat: ChatViewController?
    private var leaf: UIViewController?
    private var shown: Content?
    private var scopedConnection: ServerConnection?
    private var connectTask: Task<Void, Never>?
    /// Set on each appearance; the unlocked route spends it on one connect.
    private var connectsOnUnlock = false
    /// Until this screen starts to leave: a held chat's panel comes back only beside its chat.
    private var isOnScreen = false

    /// `navigation` is the window's unless the chat opens inside a modal that keeps its own.
    init(
        target: WorkspaceSessionNavTarget, root: AppRootEnvironment, navigation: SceneNavigation? = nil,
        text: String = "", files: [PendingFileReference] = []
    ) {
        self.target = target
        self.root = root
        self.navigation = navigation ?? root.navigation
        opening = (text, files)
        super.init(nibName: nil, bundle: nil)
        traitOverrides.appRootEnvironment = root
        navigationItem.largeTitleDisplayMode = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isOnScreen = true
        navigationController?.setToolbarHidden(true, animated: animated)
        connectsOnUnlock = true
        setNeedsUpdateProperties()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isOnScreen = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        connectsOnUnlock = false
        connectTask?.cancel()
        connectTask = nil
    }

    /// On every appearance of the unlocked route: make this session's server
    /// the active one, then use its connection. A locked session connects
    /// nothing until it unlocks.
    private func connectIfAppearing() {
        guard connectsOnUnlock else { return }
        connectsOnUnlock = false
        connectTask?.cancel()
        let coordinator = root.coordinator
        let serverId = target.serverId
        connectTask = Task { [weak self] in
            guard await coordinator.switchToServerReady(serverId) else { return }
            guard !Task.isCancelled else { return }
            self?.scopedConnection = coordinator.connection(for: serverId)
            self?.setNeedsUpdateProperties()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Build the chat before the first layout, not one pass later.
        updateContent()
    }

    override func updateProperties() {
        super.updateProperties()
        updateContent()
    }

    private func updateContent() {
        view.backgroundColor = root.themeStore.backgroundColor
        let locks = ScopedLockService.shared
        // The session's workspace comes from the store, read live: a refreshed
        // record can move a session into a locked workspace after this route
        // was pushed, and the pushed target only holds what was known then.
        let lockTarget = locks.sessionTarget(
            serverId: target.serverId,
            sessionId: target.sessionId,
            workspaceId: locks.sessionLookup(target.serverId, target.sessionId)?.workspaceId ?? target.workspaceId
        )
        // A notification or deep-link open already awaited
        // `switchToServerReady`: reuse that connection at once so the chat
        // binds its session stream instead of sitting on "Connecting…".
        let connection = scopedConnection ?? root.coordinator.connection(for: target.serverId)
        if locks.isLocked(lockTarget) {
            // The question's large sheet, and a file opened from it, stand over the window, not in the chat.
            chat?.composer.bar.askCard?.tearDown()
            if let chat, Router.keepsOpen(from: chat) || chat.attachedLeaf.holdsWork {
                heldChat = chat
            }
            // No keyboard, which shows what was typed last, over the cover. A search field may be in the panel's bar.
            chat?.attachedLeaf.frontScreen?.navigationController?.view.endEditing(true)
            show(.lockCover) {
                ShellRouteScreens.sessionLockCover(
                    target: lockTarget,
                    title: locks.sessionLookup(target.serverId, target.sessionId)?.displayTitle
                        ?? String(localized: "Session")
                )
            }
        } else {
            connectIfAppearing()
            if let connection {
                showChat(connection: connection)
            } else {
                show(.connecting) { ShellRouteScreens.connecting(root: root) }
            }
        }

        // The chat writes the bar; the lock cover and "Connecting…" keep Back
        // and the main pane's sidebar button.
        if chat == nil {
            navigationItem.title = nil
            navigationItem.titleView = nil
            navigationItem.rightBarButtonItems = nil
            navigationItem.hidesBackButton = false
            navigationItem.setLeadingItems([])
        }
    }

    private func show(_ content: Content, make: () -> UIViewController) {
        guard shown != content else { return }
        removeCurrent()
        let controller = make()
        embed(controller)
        leaf = controller
        shown = content
    }

    private func showChat(connection: ServerConnection) {
        guard shown != .chat else { return }
        removeCurrent()
        let chat = heldChat.flatMap { $0.connection === connection ? $0 : nil } ?? ChatViewController(
            sessionId: target.sessionId,
            connection: connection,
            navigation: navigation,
            serverIdHint: target.serverId,
            workspaceIdHint: connection.sessionReentryWorkspaceId(
                for: target.sessionId,
                workspaceIdHint: target.workspaceId
            ),
            routeScope: connection.sessionStore.routeScope(for: target.sessionId) ?? target.routeScope,
            initialInputText: opening.text,
            initialPendingFiles: opening.files
        )
        opening = ("", [])
        let wasHeld = heldChat === chat
        heldChat = nil
        embed(chat)
        if wasHeld {
            // What changed while it was held shows now.
            chat.setNeedsUpdateProperties()
            // Off screen, the chat's own appearance brings the panel back.
            if isOnScreen { chat.attachedLeaf.screenCame() }
        }
        self.chat = chat
        shown = .chat
    }

    private func embed(_ controller: UIViewController) {
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        controller.didMove(toParent: self)
    }

    /// Locking takes the chat away; its disappearance releases the session.
    private func removeCurrent() {
        chat?.attachedLeaf.screenLeft()
        let current = chat ?? leaf
        chat = nil
        leaf = nil
        guard let current else { return }
        current.willMove(toParent: nil)
        current.view.removeFromSuperview()
        current.removeFromParent()
    }
}
