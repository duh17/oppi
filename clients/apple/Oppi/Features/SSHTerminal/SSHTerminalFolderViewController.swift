import UIKit

/// Opens the folder terminal for one saved host: the connecting, password, and
/// host-trust states, then the live terminal. The terminal belongs to
/// `SSHTerminalRegistry` from the moment it opens, so leaving this screen keeps
/// it and pressing Terminal again for the same folder returns to it.
///
/// Which terminal that is depends on the host's Run on Connect command
/// (`SSHTerminalFolderEntry.prepare`): a multiplexer that opens folders inside
/// its own terminal (Herdr) shows the host's terminal and hands it the folder, a
/// multiplexer that wants a terminal of its own (tmux) gets one running its
/// attach command, and a plain host gets the login shell in the folder.
/// A connecting screen that only exists to open a terminal and leaves with it
/// when the terminal closes (`SSHTerminalFolderViewController`,
/// `SSHTerminalRexPaneViewController`).
@MainActor
protocol SSHTerminalOpener: UIViewController {
    func leave()
}

final class SSHTerminalFolderViewController: UIViewController, SSHTerminalOpener {
    /// Follows the password sheet's Save Password toggle, like the host list's
    /// connecting profile, so the saved choice is the one used and stored.
    private var profile: SSHTerminalProfile
    private let target: SSHTerminalFolderTarget
    private let session = SSHTerminalConnectSession()
    private var chrome: SSHTerminalConnectChrome?
    /// The connecting and failed states, in a view this screen owns so a test or
    /// driver can query Retry inside its scope. The state kind rides on
    /// `accessibilityValue` because one view cannot carry two identifiers.
    private let stateView = UIContentUnavailableView(loadState: .loading(nil))

    /// What `stateView` is showing, for the accessibility value and for tests.
    enum ShownState: String {
        case connecting
        case failure
    }

    /// The terminal has been reached. From then on this connecting screen's job
    /// is done, so it leaves with the terminal instead of waiting to be popped.
    private var hasShownTerminal = false

    init(profile: SSHTerminalProfile, target: SSHTerminalFolderTarget) {
        self.profile = profile.normalized()
        self.target = target
        super.init(nibName: nil, bundle: nil)
        title = (target.folder as NSString).lastPathComponent
        navigationItem.largeTitleDisplayMode = .inline
        // The folder is what makes this terminal different from the host's own.
        navigationItem.backBarButtonItem = UIBarButtonItem(title: String(localized: "Terminal"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "sshTerminal.folder"
        stateView.accessibilityIdentifier = "sshTerminal.folder.state"
        stateView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stateView)
        NSLayoutConstraint.activate([
            stateView.topAnchor.constraint(equalTo: view.topAnchor),
            stateView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stateView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stateView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        chrome = SSHTerminalConnectChrome(
            host: self,
            session: session,
            profile: { [weak self] in self?.profile ?? SSHTerminalProfile() },
            setProfile: { [weak self] in self?.profile = $0 },
            editHost: { [weak self] in self?.editHost() },
            submitPassword: { [weak self] password in self?.connect(password: password) },
            onSaved: { [weak self] _ in self?.setNeedsUpdateProperties() }
        )
        connect()
        setNeedsUpdateProperties()
    }

    /// A swipe back from the terminal returns here; this screen then leaves
    /// too, so Back keeps going to the chat or workspace that opened it.
    /// Leaving from `viewDidAppear` keeps the two transitions in order.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if hasShownTerminal, !session.showsTerminal {
            leave()
        }
    }

    /// Leaves with the terminal this screen opened; the terminal's Back comes
    /// here directly, so this connecting page is never shown on the way out.
    ///
    /// As a pane's first screen (the chat's Terminal button, the pane menu's
    /// Terminal), leaving closes the pane, and the terminal ends with it:
    /// nothing is left there to return to it from. Pushed over a chat or
    /// presented, the terminal stays in `SSHTerminalRegistry`, and Terminal
    /// again for this folder returns to it.
    func leave() {
        let closesPane = navigationController?.viewControllers.first === self
            && navigationController?.presentingViewController == nil
        if closesPane, let channel = session.channel {
            session.registry.close(channel, reason: "Closed by you.")
        }
        if let channel = session.channel, let identity = session.terminalIdentity(for: channel) {
            session.registry.clearDictationDraftsIfUnheld(for: identity)
        }
        Router.finish(self)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        chrome?.hostDidDisappear()
    }

    override func updateProperties() {
        super.updateProperties()
        _ = session.connecting
        _ = session.failure
        _ = session.passwordPrompt
        _ = session.showsTerminal
        let palette = sshTerminalThemeID.palette
        view.backgroundColor = palette.ui.bg
        let folder = target.folderLabel
        let state: LoadState
        if let failure = session.failure {
            stateView.accessibilityValue = ShownState.failure.rawValue
            // Retry is for a failure the person can act on; a live shell is the
            // terminal screen, and a password or trust sheet is over this one.
            let canRetry = !(session.connecting || session.showsTerminal || session.passwordPrompt)
            state = .failed(
                title: String(localized: "Could not open \(folder) on \(profile.endpointLabel)"),
                message: failure,
                retry: canRetry ? RetryAction { [weak self] in self?.connect() } : nil
            )
        } else {
            stateView.accessibilityValue = ShownState.connecting.rawValue
            state = .loading(multiplexerLabel(folder))
        }
        stateView.configuration = UIContentUnavailableConfiguration.loadState(
            state,
            palette: palette,
            background: palette.ui.bg
        )
        if session.showsTerminal { hasShownTerminal = true }
        chrome?.sync()
    }

    /// Edit Host in the terminal's … menu opens the saved host's form over
    /// whichever screen is on top (the terminal, once this screen has gone).
    private func editHost() {
        let presenter = navigationController?.topViewController ?? self
        // The terminal now shown, which the switcher may have changed.
        Router.push(SSHTerminalSetupViewController(profileID: session.connectedProfile?.id ?? profile.id), from: presenter)
    }

    private func connect(password: String? = nil) {
        // What this folder opens in, decided again on every attempt: the host's
        // own multiplexer terminal, a folder terminal running its command, or
        // the plain login shell.
        SSHTerminalFolderEntry.prepare(session: session, profile: profile, target: target)
        session.connect(
            profile: profile,
            suppliedPassword: password
        )
    }

    /// The connecting line, naming the multiplexer when the folder opens inside
    /// one, so the wait says where the folder will land.
    private func multiplexerLabel(_ folder: String) -> String {
        guard let kind = SSHTerminalMultiplexerKind.detected(in: profile.startupCommand) else {
            return String(localized: "Connecting to \(profile.endpointLabel)…")
        }
        return String(localized: "Opening \(folder) in \(kind.multiplexer.name) on \(profile.endpointLabel)…")
    }
}

extension SSHTerminalFolderViewController: LockedPage {
    var pageLock: ScopedLockTarget? { target.lock }
}
