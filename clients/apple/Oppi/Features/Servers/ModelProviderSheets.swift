import AuthenticationServices
import UIKit

/// One provider sign-in attempt as a sheet: where it stands, the sign-in
/// link, a prompt or authorization code to answer, the server's progress and
/// errors, and Cancel Sign-In (Done once it settles). Model Providers owns the
/// attempt: closing the sheet does not cancel it.
///
/// A `ListScreenController`: the base owns the list, the section headings, and
/// the rows redrawn only when their inputs change, so typing keeps the answer
/// field's selection.
@MainActor
final class ProviderSignInViewController: ListScreenController<ProviderSignInViewController.Section, ProviderSignInViewController.Item> {
    enum Section: Hashable, Sendable {
        case summary, signIn, prompt, manualCode, progress, error, notices, finish
    }

    enum Item: Hashable, Sendable {
        case value(String)
        case openLink
        case linkUnavailable
        case instructions
        case option(String)
        case input
        case submit
        case progress
        case error
        case gone
        case refreshError
        case actionError
        case finish
    }

    let attempt: ProviderAuthFlowAttempt
    private let root: AppRootEnvironment
    /// The visible server's id: another server's attempt names its server.
    private let visibleServerId: () -> String?
    private let onDone: () -> Void
    private let onCancel: () -> Void
    private var webAuthSession: ASWebAuthenticationSession?
    private var webAuthContextProvider: WebAuthPresentationContextProvider?
    private var webAuthGeneration = 0
    /// The sign-in page this sheet opened by itself (a phone-loopback sign-in opens as soon as its link arrives).
    private var autoOpenedSignInURL: String?
    /// The first-use notice is waiting to present or showing.
    private var isNoticePending = false

    #if DEBUG
    private var hasActiveTestWebAuthSession = false
    /// Replaces `ASWebAuthenticationSession` startup in unit tests.
    /// Parameters: `(url, callbackScheme, prefersEphemeral, completion)`.
    var _startWebAuthSessionForTesting: (
        (URL, String, Bool, @escaping @MainActor (URL?, (any Error)?) -> Void) -> Bool
    )?
    /// Invoked in unit tests when an active test web-auth session is cancelled.
    var _onCancelWebAuthSessionForTesting: (() -> Void)?
    /// Replaces `root.opener.follow(.webLink(url))` in unit tests.
    var _openExternalBrowserForTesting: ((URL) -> Void)?
    #endif

    init(
        attempt: ProviderAuthFlowAttempt,
        root: AppRootEnvironment,
        visibleServerId: @escaping () -> String?,
        onDone: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.attempt = attempt
        self.root = root
        self.visibleServerId = visibleServerId
        self.onDone = onDone
        self.onCancel = onCancel
        super.init(
            title: "Sign in to \(attempt.providerName)",
            listIdentifier: "server.modelProviders.signIn",
            headers: true, footers: true, dismissesKeyboardOnDrag: true
        )
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }

    /// The host on this phone answers the sign-in page's loopback redirect: the flow finishes without a pasted code.
    private var finishesByLoopback: Bool { attempt.oauth?.phoneLoopbackCallback == true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // What waits for a window (the sign-in page, the notice) goes now.
        setNeedsUpdateProperties()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || isMovingFromParent || navigationController?.isBeingDismissed == true {
            cancelWebAuthSession()
        }
    }

    override func updateProperties() {
        // A cancel in flight must finish before the sheet can go.
        isModalInPresentation = attempt.isCancelling
        if attempt.isSettled {
            cancelWebAuthSession()
        } else {
            openLoopbackSignInIfReady()
        }
        if attempt.flow.status == .completed {
            showFirstUseNoticeIfNeeded()
        }
        super.updateProperties()
    }

    /// A phone-loopback sign-in opens its page in the in-app sign-in browser as soon as the link arrives: there is
    /// nothing to paste, so nothing to read first. Open sign-in page reopens it.
    private func openLoopbackSignInIfReady() {
        guard finishesByLoopback, view.window != nil, let auth = attempt.flow.auth, auth.url != autoOpenedSignInURL,
              let url = ProviderAuthFlowPresentation.signInURL(auth.url),
              case .webAuthenticationSession = ProviderAuthFlowPresentation.signInBrowserMode(
                  for: url, phoneLoopbackCallback: true
              ) else { return }
        autoOpenedSignInURL = auth.url
        openSignInPage()
    }

    // MARK: - First-use notice

    /// The notice a provider's sign-in program asks to show once, after the first sign-in, with Got it and
    /// Manage usage (the provider's usage page).
    private func showFirstUseNoticeIfNeeded() {
        guard !isNoticePending, let presentation = attempt.oauth?.presentation, let notice = presentation.notice,
              let usageURL = presentation.manageUsageURL,
              !ProviderSignInNotice.wasShown(providerId: attempt.flow.providerId) else { return }
        isNoticePending = true
        presentNoticeWhenClear(notice, usageURL: usageURL)
    }

    /// The flow completes while the sign-in browser is still over this sheet, and closing it takes a moment: a
    /// notice presented over it would close with it. So the notice waits until nothing is presented over the sheet,
    /// and counts as shown only once it presented. The wait has no retry limit on purpose: the sign-in browser can
    /// stay open for any time, and a limit would drop the notice. It ends when the sheet leaves its window.
    private func presentNoticeWhenClear(_ notice: ProviderSignInPresentation.Notice, usageURL: URL) {
        guard view.window != nil else {
            isNoticePending = false
            return
        }
        let host = navigationController ?? self
        if let presented = host.presentedViewController {
            let retry = { [weak self] in self?.presentNoticeWhenClear(notice, usageURL: usageURL) }
            if let coordinator = presented.transitionCoordinator,
               coordinator.animate(alongsideTransition: nil, completion: { _ in Task { @MainActor in retry() } }) {
                return
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                retry()
            }
            return
        }
        let providerId = attempt.flow.providerId
        Confirmation(
            title: notice.title,
            message: notice.message,
            actionTitle: "Manage usage",
            style: .alert,
            isDestructive: false,
            cancelTitle: "Got it",
            prefersCancel: true,
            actionIdentifier: "server.modelProviders.signIn.notice.manageUsage",
            cancelIdentifier: "server.modelProviders.signIn.notice.gotIt"
        ).present(
            from: self,
            anchor: nil,
            onConfirm: { [weak self] in self?.openExternalBrowser(usageURL) },
            onPresented: { ProviderSignInNotice.markShown(providerId: providerId) },
            onUnableToPresent: { [weak self] in self?.isNoticePending = false }
        )
    }

    // MARK: - List

    private var statusText: String {
        if attempt.isGone { return "No longer on the server" }
        // The code arrives by itself; the paste field is only a fallback.
        if finishesByLoopback, attempt.flow.status == .awaitingManualCode {
            return ProviderAuthFlowPresentation.statusText(.awaitingExternal)
        }
        return ProviderAuthFlowPresentation.statusText(attempt.flow.status)
    }

    private var isBusy: Bool { attempt.isCancelling || attempt.isSubmitting }

    private var canSubmit: Bool {
        guard !isBusy else { return false }
        switch attempt.flow.status {
        case .awaitingPrompt:
            return !attempt.input.isEmpty || attempt.flow.prompt?.allowEmpty == true
        case .awaitingManualCode:
            return !attempt.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return false
        }
    }

    override func sections() -> [ListSection<Section, Item>] {
        let flow = attempt.flow
        var summary: [Item] = [.value("Provider"), .value("Status")]
        if attempt.serverId != visibleServerId() { summary.append(.value("Server")) }
        var sections: [ListSection<Section, Item>] = [ListSection(.summary, items: summary)]

        if let auth = flow.auth {
            var items: [Item] = [ProviderAuthFlowPresentation.signInURL(auth.url) == nil ? .linkUnavailable : .openLink]
            if auth.instructions?.isEmpty == false { items.append(.instructions) }
            sections.append(ListSection(.signIn, header: "Sign In", items: items))
        }
        if flow.status == .awaitingPrompt, let prompt = flow.prompt {
            let items: [Item]
            if let options = prompt.options, !options.isEmpty {
                items = Self.unique(options.map(\.id)).map(Item.option)
            } else {
                items = [.input, .submit]
            }
            sections.append(ListSection(.prompt, header: prompt.message, items: items))
        }
        let manualCode = flow.status == .awaitingManualCode
        if manualCode, !finishesByLoopback {
            sections.append(ListSection(.manualCode, header: "Authorization Code", items: [.input, .submit]))
        }
        if flow.lastProgress?.isEmpty == false {
            sections.append(ListSection(.progress, header: "Progress", items: [.progress]))
        }
        if flow.error?.isEmpty == false {
            sections.append(ListSection(.error, header: "Error", items: [.error]))
        }
        if manualCode, finishesByLoopback {
            sections.append(ListSection(
                .manualCode,
                header: "If Sign-In Doesn't Finish",
                footer: "Sign-in finishes on its own when the page returns to this device. If the page stays open instead, copy its address and paste it here.",
                items: [.input, .submit]
            ))
        }
        var notices: [Item] = []
        if attempt.isGone { notices.append(.gone) }
        if attempt.refreshError != nil, !attempt.isSettled { notices.append(.refreshError) }
        if attempt.actionError?.isEmpty == false { notices.append(.actionError) }
        if !notices.isEmpty {
            sections.append(ListSection(.notices, items: notices))
        }
        sections.append(ListSection(.finish, items: [.finish]))
        return sections
    }

    /// The sign-in link, the question, the code, the progress, and the error
    /// carry headings; the summary and the notices do not.
    override func showsHeader(for section: Section) -> Bool {
        switch section {
        case .signIn, .prompt, .manualCode, .progress, .error: true
        case .summary, .notices, .finish: false
        }
    }

    /// Only the Submit row changes while typing, so the field keeps its
    /// selection and the keyboard.
    override func inputs(of item: Item) -> AnyHashable {
        let flow = attempt.flow
        return switch item {
        case .value: AnyHashable([AnyHashable(statusText), AnyHashable(attempt.serverName), AnyHashable(attempt.providerName)])
        case .openLink, .linkUnavailable: AnyHashable([AnyHashable(flow.auth?.url)])
        case .instructions: AnyHashable([AnyHashable(flow.auth?.instructions)])
        case .option: AnyHashable([AnyHashable(isBusy), AnyHashable(flow.prompt?.options?.map(\.label))])
        case .input: AnyHashable([AnyHashable(isBusy), AnyHashable(flow.status.rawValue), AnyHashable(flow.prompt?.placeholder)])
        case .submit: AnyHashable([AnyHashable(canSubmit)])
        case .progress: AnyHashable([AnyHashable(flow.lastProgress)])
        case .error: AnyHashable([AnyHashable(flow.error)])
        case .refreshError: AnyHashable([AnyHashable(attempt.refreshError)])
        case .actionError: AnyHashable([AnyHashable(attempt.actionError)])
        case .finish: AnyHashable([AnyHashable(attempt.isSettled), AnyHashable(attempt.isCancelling)])
        case .gone: AnyHashable(0)
        }
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    // MARK: - Rows

    private lazy var field = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, _ in
        self?.configureInput(cell)
    }

    // A registration must exist before the first row is dequeued.
    override func prepareRegistrations() {
        _ = field
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        item == .input
            ? collectionView.dequeueConfiguredReusableCell(using: field, for: indexPath, item: item)
            : cardCell(for: item, at: indexPath)
    }

    private func configureInput(_ cell: SSHTerminalTextFieldCell) {
        let isPrompt = attempt.flow.status == .awaitingPrompt
        let palette = palette
        cell.configure(
            text: attempt.input,
            placeholder: isPrompt
                ? attempt.flow.prompt?.placeholder ?? "Enter response"
                : "Paste authorization code or redirect URL",
            identifier: "server.modelProviders.signIn.input",
            keyboard: isPrompt ? .default : .URL,
            textColor: palette.ui.fg,
            enabled: !isBusy,
            returnKey: .go,
            onReturn: { [weak self] in self?.submit() },
            onChange: { [weak self] text in self?.attempt.input = text }
        )
    }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        let flow = attempt.flow
        switch item {
        case .value(let title):
            ListScreen.staticRow(cell, identifier: "server.modelProviders.signIn.\(title.lowercased())")
            let value = switch title {
            case "Provider": attempt.providerName
            case "Status": statusText
            default: attempt.serverName
            }
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 11, leading: 0, bottom: 11, trailing: 0)) {
                ControlRowViews.valueRow(title, value, palette: palette, style: .body)
            }
        case .openLink:
            let title = "Open sign-in page on \(PlatformCapabilities.deviceName)"
            ListScreen.buttonRow(cell, identifier: "server.modelProviders.signIn.open", label: title) { [weak self] in
                self?.openSignInPage()
            }
            cell.contentConfiguration = Self.actionContent(title, systemImage: "safari", color: palette.ui.blue)
        case .input:
            // The text field row (`configureInput`).
            break
        case .linkUnavailable:
            ListScreen.staticRow(cell)
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.label("This sign-in link cannot be opened on \(PlatformCapabilities.deviceName).", style: .footnote, color: palette.ui.comment)
            }
        case .instructions:
            ListScreen.staticRow(cell)
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.selectableText(flow.auth?.instructions ?? "", style: .footnote, color: palette.ui.fg)
            }
        case .option(let id):
            let label = flow.prompt?.options?.first { $0.id == id }?.label ?? id
            ListScreen.buttonRow(cell, identifier: "server.modelProviders.signIn.option.\(id)", label: label, enabled: !isBusy) { [weak self] in
                guard let attempt = self?.attempt else { return }
                Task { await attempt.submitPromptResponse(id) }
            }
            cell.contentConfiguration = Self.actionContent(label, color: isBusy ? palette.comment : palette.blue)
        case .submit:
            let enabled = canSubmit
            ListScreen.buttonRow(cell, identifier: "server.modelProviders.signIn.submit", label: "Submit", enabled: enabled) { [weak self] in
                self?.submit()
            }
            cell.contentConfiguration = Self.actionContent("Submit", color: enabled ? palette.blue : palette.comment)
        case .progress:
            ListScreen.staticRow(cell)
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.selectableText(flow.lastProgress ?? "", style: .footnote, color: palette.ui.fg)
            }
        case .error:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.signIn.error")
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.selectableText(flow.error ?? "", style: .body, color: palette.ui.red)
            }
        case .gone:
            ListScreen.staticRow(cell)
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.label(
                    "The server no longer has this sign-in attempt. It may have expired or the server restarted.",
                    style: .footnote,
                    color: palette.ui.fg
                )
            }
        case .refreshError:
            ListScreen.staticRow(cell)
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.label(self.attempt.refreshError, style: .footnote, color: palette.ui.orange)
            }
        case .actionError:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.signIn.actionError")
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.label(self.attempt.actionError, style: .body, color: palette.ui.red)
            }
        case .finish:
            if attempt.isSettled {
                ListScreen.buttonRow(cell, identifier: "server.modelProviders.signIn.done", label: "Done") { [weak self] in
                    self?.cancelWebAuthSession()
                    self?.onDone()
                }
                cell.contentConfiguration = Self.actionContent("Done", color: palette.ui.blue)
            } else {
                let cancelling = attempt.isCancelling
                let title = cancelling ? "Cancelling…" : "Cancel Sign-In"
                ListScreen.buttonRow(cell, identifier: "server.modelProviders.signIn.cancel", label: title, enabled: !cancelling) { [weak self] in
                    self?.cancelWebAuthSession()
                    self?.onCancel()
                }
                cell.contentConfiguration = Self.actionContent(title, color: cancelling ? palette.comment : palette.red)
                if cancelling {
                    let spinner = UIActivityIndicatorView(style: .medium)
                    spinner.startAnimating()
                    cell.accessories = [.customView(configuration: .init(customView: spinner, placement: .leading()))]
                }
            }
        }
    }

    private static func actionContent(_ title: String, systemImage: String? = nil, color: UIColor) -> UIListContentConfiguration {
        var content = UIListContentConfiguration.cell()
        content.text = title
        content.textProperties.color = color
        if let systemImage {
            content.image = UIImage(systemName: systemImage)
            content.imageProperties.tintColor = color
        }
        return content
    }

    // MARK: - Actions

    private func submit() {
        guard canSubmit else { return }
        let attempt = attempt
        view.endEditing(true)
        if attempt.flow.status == .awaitingPrompt {
            let value = attempt.input
            Task { await attempt.submitPromptResponse(value) }
        } else {
            Task { await attempt.submitManualCode() }
        }
    }

    private func openSignInPage() {
        guard let auth = attempt.flow.auth, let url = ProviderAuthFlowPresentation.signInURL(auth.url) else { return }
        switch ProviderAuthFlowPresentation.signInBrowserMode(
            for: url,
            phoneLoopbackCallback: attempt.oauth?.phoneLoopbackCallback == true
        ) {
        case .externalBrowser:
            attempt.logStep("page opened", metadata: ["browser": "safari"])
            openExternalBrowser(url)
        case .webAuthenticationSession(let callbackScheme):
            attempt.logStep("page opened", metadata: ["browser": "auth_session"])
            startWebAuthenticationSession(url: url, callbackScheme: callbackScheme)
        }
    }

    private func openExternalBrowser(_ url: URL) {
        #if DEBUG
        if let openForTesting = _openExternalBrowserForTesting {
            openForTesting(url)
            return
        }
        #endif
        root.opener.follow(.webLink(url))
    }

    private func startWebAuthenticationSession(url: URL, callbackScheme: String) {
        cancelWebAuthSession()
        let generation = webAuthGeneration
        // Non-ephemeral so OAuth sign-in uses Safari sessions, Passwords, and passkeys.
        let prefersEphemeral = false

        #if DEBUG
        if let startForTesting = _startWebAuthSessionForTesting {
            hasActiveTestWebAuthSession = true
            let started = startForTesting(url, callbackScheme, prefersEphemeral) { [weak self] callbackURL, error in
                self?.handleWebAuthCompletion(
                    generation: generation,
                    expectedScheme: callbackScheme,
                    originalURL: url,
                    callbackURL: callbackURL,
                    error: error
                )
            }
            if !started, generation == webAuthGeneration {
                hasActiveTestWebAuthSession = false
                openExternalBrowser(url)
            }
            return
        }
        #endif

        guard let anchor = view.window else {
            openExternalBrowser(url)
            return
        }

        let completion: ASWebAuthenticationSession.CompletionHandler = { [weak self] callbackURL, error in
            Task { @MainActor [weak self] in
                self?.handleWebAuthCompletion(
                    generation: generation,
                    expectedScheme: callbackScheme,
                    originalURL: url,
                    callbackURL: callbackURL,
                    error: error
                )
            }
        }
        let session = ASWebAuthenticationSession(
            url: url,
            callback: .customScheme(callbackScheme),
            completionHandler: completion
        )
        let contextProvider = WebAuthPresentationContextProvider(anchor: anchor)
        session.presentationContextProvider = contextProvider
        session.prefersEphemeralWebBrowserSession = prefersEphemeral
        webAuthContextProvider = contextProvider
        webAuthSession = session
        if !session.start() {
            attempt.logStep("auth session did not start", warning: true)
            if generation == webAuthGeneration {
                webAuthSession = nil
                webAuthContextProvider = nil
            }
            openExternalBrowser(url)
        }
    }

    private func handleWebAuthCompletion(
        generation: Int,
        expectedScheme: String,
        originalURL: URL,
        callbackURL: URL?,
        error: (any Error)?
    ) {
        guard generation == webAuthGeneration else { return }
        attempt.logStep(
            "auth session ended",
            metadata: ["callback": callbackURL == nil ? "0" : "1", "errorCode": (error as NSError?).map { String($0.code) } ?? ""]
        )
        webAuthSession = nil
        webAuthContextProvider = nil
        #if DEBUG
        hasActiveTestWebAuthSession = false
        #endif
        if let callbackURL {
            guard !attempt.isSettled,
                  ProviderAuthFlowPresentation.matchesCallbackScheme(callbackURL, expectedScheme: expectedScheme) else {
                return
            }
            attempt.input = callbackURL.absoluteString
            if attempt.flow.status == .awaitingManualCode {
                Task { await attempt.submitManualCode() }
            }
            return
        }
        if let authError = error as? ASWebAuthenticationSessionError,
           authError.code == .canceledLogin {
            return
        }
        if error != nil, !attempt.isSettled {
            openExternalBrowser(originalURL)
        }
    }

    private func cancelWebAuthSession() {
        webAuthGeneration += 1
        webAuthSession?.cancel()
        webAuthSession = nil
        webAuthContextProvider = nil
        #if DEBUG
        if hasActiveTestWebAuthSession {
            hasActiveTestWebAuthSession = false
            _onCancelWebAuthSessionForTesting?()
        }
        #endif
    }
}

/// Which providers' first-use sign-in notice this app has shown.
enum ProviderSignInNotice {
    private static func key(_ providerId: String) -> String { "providerSignIn.noticeShown.\(providerId)" }

    static func wasShown(providerId: String, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key(providerId))
    }

    static func markShown(providerId: String, defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: key(providerId))
    }

    #if DEBUG
    /// Screenshot previews show the notice again.
    static func forgetForPreview(providerId: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(providerId))
    }
    #endif
}

@MainActor
private final class WebAuthPresentationContextProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchor: ASPresentationAnchor

    init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor
    }
}

/// Paste or replace a provider's API key. The key goes to the server over the
/// Oppi connection; Model Providers saves it and closes the sheet on success,
/// or shows the failure here.
@MainActor
final class ProviderAPIKeyViewController: ListScreenController<ProviderAPIKeyViewController.Section, ProviderAPIKeyViewController.Item> {
    enum Section: Hashable, Sendable { case provider, key }
    enum Item: Hashable, Sendable { case provider, key, error }

    let provider: ProviderAuthProviderStatus
    private let root: AppRootEnvironment
    private let onSave: (String) -> Void
    private let saveItem = UIBarButtonItem()
    private let savingItem: UIBarButtonItem = {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        return UIBarButtonItem(customView: spinner)
    }()

    private var draft = "" {
        didSet { setNeedsUpdateProperties() }
    }

    /// A save is running: Save waits, and the sheet stays.
    var isSaving = false {
        didSet { setNeedsUpdateProperties() }
    }

    /// The last save's failure.
    var errorMessage: String? {
        didSet { setNeedsUpdateProperties() }
    }

    init(provider: ProviderAuthProviderStatus, root: AppRootEnvironment, onSave: @escaping (String) -> Void) {
        self.provider = provider
        self.root = root
        self.onSave = onSave
        super.init(
            title: provider.apiKeyActionTitle,
            listIdentifier: "server.modelProviders.apiKey",
            headers: true, footers: true, dismissesKeyboardOnDrag: true
        )
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }
    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var footerText: String {
        let delivery = "The key is sent directly to your server over the existing Oppi connection and saved there."
        return provider.configuredAuth != nil && provider.credentialType == nil
            ? delivery + " A saved key takes precedence over the one the server is configured with."
            : delivery
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        })
        saveItem.primaryAction = UIAction(title: "Save") { [weak self] _ in self?.save() }
        saveItem.style = .prominent
        saveItem.accessibilityIdentifier = "server.modelProviders.apiKey.save"
    }

    override func updateProperties() {
        saveItem.isEnabled = !trimmedDraft.isEmpty
        let trailing = isSaving ? savingItem : saveItem
        if navigationItem.rightBarButtonItem !== trailing {
            navigationItem.rightBarButtonItem = trailing
        }
        isModalInPresentation = isSaving || !draft.isEmpty
        super.updateProperties()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let field = collectionView.visibleCells.lazy.compactMap { ($0 as? SSHTerminalTextFieldCell)?.textField }.first
        field?.becomeFirstResponder()
    }

    private func save() {
        let key = trimmedDraft
        guard !key.isEmpty, !isSaving else { return }
        view.endEditing(true)
        onSave(key)
    }

    // MARK: - List

    override func sections() -> [ListSection<Section, Item>] {
        [
            ListSection(.provider, header: "Provider", items: [.provider]),
            ListSection(
                .key,
                header: "API Key",
                footer: footerText,
                items: errorMessage == nil ? [.key] : [.key, .error]
            ),
        ]
    }

    /// Only the field row and the failure line change as they are typed or
    /// saved; the page's own symbol row does not.
    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .provider: AnyHashable([AnyHashable(provider.id), AnyHashable(provider.name)])
        case .error: AnyHashable([AnyHashable(errorMessage)])
        // Reconfiguring the field would drop its selection.
        case .key: AnyHashable(0)
        }
    }

    // MARK: - Rows

    private lazy var field = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(
            text: draft,
            placeholder: "Paste API key",
            identifier: "server.modelProviders.apiKey.field",
            isSecure: true,
            contentType: .password,
            textColor: palette.ui.fg,
            returnKey: .done,
            onReturn: { [weak self] in self?.save() },
            onChange: { [weak self] text in self?.draft = text }
        )
    }

    // A registration must exist before the first row is dequeued.
    override func prepareRegistrations() {
        _ = field
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        item == .key
            ? collectionView.dequeueConfiguredReusableCell(using: field, for: indexPath, item: item)
            : cardCell(for: item, at: indexPath)
    }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        ListScreen.staticRow(cell)
        if item == .provider {
            var content = UIListContentConfiguration.cell()
            content.text = provider.name
            content.textProperties.color = palette.ui.fg
            content.image = EntityIcon.image(.provider(provider.id), size: 18)
            content.imageProperties.maximumSize = CGSize(width: 18, height: 18)
            cell.contentConfiguration = content
        } else {
            cell.accessibilityIdentifier = "server.modelProviders.apiKey.error"
            let message = errorMessage
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.symbolLabel(
                    message ?? "",
                    systemImage: "exclamationmark.triangle.fill",
                    style: .footnote,
                    color: palette.ui.red
                )
            }
        }
    }
}
