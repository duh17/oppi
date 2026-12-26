import UIKit

/// One request that takes a yes signed on this device (`RequestApproval`): all a yes does, in the server's words and order,
/// then what the asker wrote, marked as theirs, and only after it the button. No Undo follows and no button floats, so a yes
/// is given at the end of the text or not at all.
///
/// - A lock on the chat or project it is about, on what is above them, or App Lock covers the page. It then holds nothing of the
///   request, and reads it again after the unlock.
/// - The request is read again on each appearance and return to the app. One that changed says so and starts at its top.
/// - What the page it was opened from offers for the request (`others`: Decline) stands under the button and is done there.
final class RequestApprovalViewController: ListScreenController<RequestApprovalViewController.Section, RequestApprovalViewController.Item> {
    enum Section: Hashable { case head, facts, context, verbatim, words, answer }
    enum Item: Hashable { case changed, head, fact(Int), context(Int), verbatim(Int), words, answer }

    private let request: String
    private let connection: ServerConnection
    /// The lock of the row it was opened from.
    private let about: ScopedLockTarget?
    private let locks: ScopedLockService
    private let appLock: AppLockService
    private let others: [PageButton]
    private let key: ApprovalKeyStore

    private(set) var shown: RequestApproval? { didSet { if shown != oldValue { setNeedsUpdateProperties() } } }
    /// The chat that asks, as the request itself names it; the request's own id where it names none, which nobody can place.
    private var asker: String?
    /// A yes was sent and nobody knows whether it was taken. Nothing is signed until the server said how the request stands.
    private var isUnknown = false { didSet { if isUnknown != oldValue { setNeedsUpdateProperties() } } }
    /// Why this device can't approve what is shown; nil when it can.
    private var refusal: String? { didSet { if refusal != oldValue { setNeedsUpdateProperties() } } }
    /// What this device asks its owner for.
    private var method = DeviceOwnerAuthentication.Method.passcode { didSet { if method != oldValue { setNeedsUpdateProperties() } } }
    /// It changed while the page showed it.
    private var hasChanged = false { didSet { if hasChanged != oldValue { setNeedsUpdateProperties() } } }
    /// Why it can't be read or answered any more, in place of all of it.
    private var over: String? { didSet { if over != oldValue { setNeedsUpdateProperties() } } }
    /// Why the last yes wasn't taken.
    private var trouble: String? { didSet { if trouble != oldValue { setNeedsUpdateProperties() } } }
    private(set) var approving: Task<Void, Never>? { didSet { setNeedsUpdateProperties() } }
    private var cover: ScopedLockCoverViewController?
    private var wasLocked = false
    private var expiry: Task<Void, Never>?
    private var returning: NSObjectProtocol?

    /// `others` keep their looks and act after the page has closed.
    init(
        request: String, connection: ServerConnection, about: ScopedLockTarget?, locks: ScopedLockService = .shared,
        appLock: AppLockService = .shared, others: [PageButton] = [], key: ApprovalKeyStore = ApprovalKeyStore()
    ) {
        self.request = request
        self.connection = connection
        self.about = about
        self.locks = locks
        self.appLock = appLock
        self.others = others
        self.key = key
        super.init(title: String(localized: "Request"), listIdentifier: "requestApproval.list", headers: true, footers: true)
    }

    isolated deinit {
        approving?.cancel()
        expiry?.cancel()
        returning.map(NotificationCenter.default.removeObserver)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        returning = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isShowing else { return }
                self.setNeedsLoad(.page)
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        approving?.cancel()
        expiry?.cancel()
    }

    // MARK: - Locks

    /// The lock that holds the request now: what the row said it is about, and the chat the request itself names, which stays
    /// known while a lock keeps the rest of it away. One target, so that one unlock opens it all.
    private var closedLock: ScopedLockTarget? {
        var target = about ?? own
        if about != nil, let own { target?.others.append(own) }
        return target.flatMap { locks.isLocked($0) ? $0 : nil }
    }

    /// The request's own lock, unless the row spoke of the same. A chat this device doesn't list may be in any project of the
    /// server's: it counts as locked while one of them is, as on the page the row stands on.
    private var own: ScopedLockTarget? {
        guard let server = connection.currentServerId else { return nil }
        guard let asker, asker != request || about == nil else { return about == nil ? .server(server) : nil }
        if let about, ([about] + about.others).contains(where: { $0.sessionId == asker }) { return nil }
        return locks.contentTarget(serverId: server, sessionId: asker, unplacedIn: about?.unplacedIn ?? "approval.\(request)")
    }

    /// Whether `approval` is what the person has in front of them, with nothing locked.
    private func stands(_ approval: RequestApproval) -> Bool {
        shown == approval && isShowing && closedLock == nil && !appLock.requiresUnlock()
    }

    override func updateProperties() {
        let lock = closedLock
        if let lock {
            approving?.cancel()
            cover = ScopedLockCoverViewController.sync(cover, locked: true, over: self, target: lock, title: String(localized: "Request"), locks: locks)
            (shown, over, trouble, hasChanged) = (nil, nil, nil, false)
        } else {
            cover = ScopedLockCoverViewController.sync(cover, locked: false, over: self, target: .server(""), title: "")
        }
        collectionView.isHidden = lock != nil
        let opened = wasLocked && lock == nil
        wasLocked = lock != nil
        super.updateProperties()
        if opened, isShowing { setNeedsLoad() }
    }

    // MARK: - Load

    override var loadPolicy: LoadPolicy { .eachAppearance }
    override func loadConnection() -> ServerConnection? { connection }
    override func failureTitle() -> String? { String(localized: "Couldn\u{2019}t Load Request") }

    override func load() async throws {
        guard closedLock == nil else { return }
        let api = try requireAPIClient()
        let result: Result<RequestApproval, any Error>
        do { result = .success(try await api.requestApproval(request)) } catch { result = .failure(error) }
        try Task.checkCancellation()
        if case .success(let now) = result { asker = now.card.source.session ?? request }
        // A yes on its way answers for what is shown now.
        guard closedLock == nil, approving == nil else { return setNeedsUpdateProperties() }
        switch result {
        case .success(let now):
            show(now)
            guard isUnknown else { return }
            (isUnknown, trouble) = (false, String(localized: "It still waits for your answer: nothing was approved so far."))
        case .failure(let error):
            guard Self.isFinal(error) else { throw error }
            (shown, over, trouble) = (nil, RequestApprover.words(for: error), nil)
            isUnknown = false
        }
    }

    /// The server's word on the request itself (settled, gone, not this person's), or an answer that isn't one to it.
    private static func isFinal(_ error: any Error) -> Bool {
        if case APIError.server(400, _) = error { return true }
        return error is RequestApprovalForeign || error is DecodingError
    }

    private func show(_ now: RequestApproval) {
        if let shown, shown.print != now.print {
            (hasChanged, trouble) = (true, nil)
            collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: false)
            UIAccessibility.post(notification: .announcement, argument: Self.changedWords)
        }
        (shown, over) = (now, nil)
        weigh()
        expiry?.cancel()
        let left = ElapsedCount.start(epochMilliseconds: now.card.expiresAt).timeIntervalSinceNow
        guard left > 0 else { return }
        expiry = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(left))) != nil else { return }
            self?.weigh()
        }
    }

    override func wholeScreenState() -> LoadState? {
        guard closedLock == nil else { return nil }
        if let over { return .empty(title: over, systemImage: IconRole.statusInfo.appleName) }
        return super.wholeScreenState()
    }

    // MARK: - Yes

    /// Reads anew what this device can do with what is shown.
    private func weigh() {
        method = DeviceOwnerAuthentication.method()
        refusal = shown.flatMap(refusal(of:))
    }

    private func refusal(of approval: RequestApproval) -> String? {
        let card = approval.card
        if let blocked = card.blocked { return blocked }
        if card.saysMore { return String(localized: "This request says more than this version of Oppi can show. Update Oppi, or answer it on your computer.") }
        if ElapsedCount.start(epochMilliseconds: card.expiresAt) <= Date() { return String(localized: "This request expired.") }
        if !key.hasPasscode() { return RequestApprover.words(for: ApprovalKeyStore.Failure.noPasscode) }
        guard let known = approval.approvalKey else { return nil }
        do { return try key.thumbprint() == known ? nil : RequestApprover.words(for: RequestApprover.OtherKey()) } catch { return RequestApprover.words(for: error) }
    }

    /// The first yes here explains the key it makes; the one face or passcode that follows covers both.
    private func approve() {
        weigh()
        guard approving == nil, !isUnknown, let shown, stands(shown), refusal == nil else { return }
        guard shown.approvalKey == nil else { return sign(shown) }
        Confirmation(
            title: String(localized: "Approve from This Device?"),
            message: String(localized: """
            Oppi makes a key on this device that signs only after \(proof). From now on your server takes approvals signed by it, until you remove this device. If alerts are set up for this server, it tells your paired devices.

            It keeps out anyone who holds this device but isn\u{2019}t you. It can\u{2019}t stop a program that already runs as you on your computer.
            """),
            actionTitle: String(localized: "Turn On and Approve"), style: .alert, isDestructive: false, prefersAction: true,
            actionIdentifier: "requestApproval.turnOn"
        ).present(from: self, anchor: nil) { [weak self] in
            guard let self, stands(shown) else { return }
            sign(shown)
        }
    }

    private func sign(_ approval: RequestApproval) {
        guard approving == nil, let api = connection.apiClient, let device = connection.attachedDeviceId, let server = connection.currentServerId else {
            trouble = noConnectionFailure().message
            return
        }
        trouble = nil
        let approver = RequestApprover(api: api, device: device, server: server, deviceKey: connection.loadDeviceKey, key: key)
        approving = Task { [weak self] in
            let outcome = await approver.approve(approval) { self?.stands(approval) == true }
            self?.settle(outcome)
        }
    }

    private func settle(_ outcome: RequestApprover.Outcome) {
        approving = nil
        guard isShowing, closedLock == nil else { return }
        switch outcome {
        case .approved:
            AppHaptics.success()
            let approved = String(localized: "Approved")
            UIAccessibility.post(notification: .announcement, argument: approved)
            (shown, over) = (nil, approved)
            close()
        case .changed(let now):
            AppHaptics.refused()
            show(now)
        case .cancelled: break
        case .refused(let words):
            AppHaptics.refused()
            trouble = words
            UIAccessibility.post(notification: .announcement, argument: words)
            // Settled elsewhere meanwhile, or approved though the answer got lost: the server says so.
            setNeedsLoad(.page)
        case .unknown:
            AppHaptics.refused()
            (isUnknown, trouble) = (true, RequestApprover.unknownWords)
            UIAccessibility.post(notification: .announcement, argument: RequestApprover.unknownWords)
            setNeedsLoad(.page)
        }
    }

    /// Goes back once what stood over the page is gone: the system drops a pop while the first yes's question still closes.
    private func close() {
        Task { [weak self] in
            while self?.presentedViewController != nil { try? await Task.sleep(for: .milliseconds(50)) }
            guard let self, isShowing else { return }
            Router.finish(self)
        }
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        guard closedLock == nil, let card = shown?.card else { return [] }
        var sections = [ListSection<Section, Item>(.head, items: (hasChanged ? [.changed] : []) + [.head])]
        let day = Date.FormatStyle(date: .abbreviated, time: .shortened)
        sections.append(ListSection(
            .facts,
            footer: String(localized: "Asked \(ElapsedCount.start(epochMilliseconds: card.source.at).formatted(day)). Open until \(ElapsedCount.start(epochMilliseconds: card.expiresAt).formatted(day))."),
            items: card.facts.indices.map(Item.fact)
        ))
        if let context = card.context {
            sections.append(ListSection(.context, header: String(localized: "From the agent"), items: Self.pieces(of: context).indices.map(Item.context)))
        }
        if let verbatim = card.verbatim {
            sections.append(ListSection(.verbatim, header: verbatim.title, items: Self.pieces(of: verbatim.text).indices.map(Item.verbatim)))
        }
        if answerWords != nil { sections.append(ListSection(.words, items: [.words])) }
        sections.append(ListSection(.answer, items: [.answer]))
        return sections
    }

    /// Lines only between facts: a long text's rows are one text.
    override func layoutSection(for section: Section, environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection? {
        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.backgroundColor = .clear
        configuration.showsSeparators = section == .facts
        configuration.headerMode = showsHeader(for: section) ? .supplementary : .none
        configuration.footerMode = section == .facts ? .supplementary : .none
        return .list(using: configuration, layoutEnvironment: environment)
    }

    override func showsHeader(for section: Section) -> Bool { section == .context || section == .verbatim }

    override var rowStyle: ListRowStyle { .card }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .words: AnyHashable(answerWords)
        case .answer: AnyHashable([shown?.print, refusal, "\(approving != nil)", "\(isUnknown) \(isUnknown && isLoading)", "\(collectionView.bounds.width)", method.name])
        default: AnyHashable(shown?.print)
        }
    }

    /// Over the buttons: that nobody knows how a yes ended, why there is no button to approve, else what went wrong.
    private var answerWords: String? { isUnknown ? trouble : refusal ?? trouble }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        guard let card = shown?.card else { return }
        let style = SettingsStyle.current
        let palette = ThemeRuntimeState.currentPalette()
        switch item {
        case .changed:
            ListScreen.staticRow(cell, identifier: "requestApproval.changed")
            cell.contentConfiguration = ControlViewContent(insets: PageCardView.insets) {
                ControlRowViews.symbolLabel(Self.changedWords, systemImage: IconRole.statusInfo.appleName, style: .subheadline, color: palette.ui.orange)
            }
        case .head:
            ListScreen.staticRow(cell, identifier: "requestApproval.head")
            cell.contentConfiguration = ControlViewContent(insets: PageCardView.insets) {
                PageCardView.words(
                    source: PageCardView.source(
                        card.source.who, icon: .icon(.entitySession), place: card.source.place.isEmpty ? nil : card.source.place,
                        placeIcon: .icon(.entityWorkspace), style: style
                    ),
                    sign: PageCardView.sign(.waiting, palette: palette), time: nil, headline: card.headline, reason: nil, isLarge: Self.isLarge, style: style
                )
            }
        case .fact(let index):
            guard card.facts.indices.contains(index) else { return }
            let fact = card.facts[index]
            ListScreen.staticRow(cell, identifier: "requestApproval.fact.\(index)")
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                ControlRowViews.stack([
                    ControlRowViews.label(fact.label, style: .subheadline, color: style.value), ControlRowViews.label(fact.value, style: .body, color: style.title),
                ], spacing: 2)
            }
        case .context(let index):
            configureAsker(cell, Self.pieces(of: card.context ?? ""), index, identifier: "requestApproval.context.\(index)", isMono: false, palette: palette)
        case .verbatim(let index):
            configureAsker(cell, Self.pieces(of: card.verbatim?.text ?? ""), index, identifier: "requestApproval.verbatim.\(index)", isMono: true, palette: palette)
        case .words:
            let words = answerWords
            ListScreen.staticRow(cell, identifier: "requestApproval.words")
            cell.contentConfiguration = ControlViewContent(insets: PageCardView.insets) { ControlRowViews.label(words, style: .body, color: style.title) }
        case .answer:
            ListScreen.staticRow(cell)
            ListScreen.background(cell, grouped: false, palette: palette)
            let buttons = answerButtons
            let width = collectionView.bounds.width - collectionView.safeAreaInsets.left - collectionView.safeAreaInsets.right - 40
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 4, leading: 0, bottom: 12, trailing: 0), followsLayoutMargins: false) {
                PageButtonsView(buttons, on: .content, width: width, isLarge: Self.isLarge, style: style)
            }
        }
    }

    private var answerButtons: [PageButton] {
        let isBusy = approving != nil
        var buttons = others.map { other in
            var button = other
            button.isEnabled = other.isEnabled && !isBusy
            button.action = { [weak self] in
                guard let self else { return }
                Router.finish(self, completion: other.action)
            }
            return button
        }
        if isUnknown {
            buttons.insert(PageButton(
                title: String(localized: "Check Again"), meaning: .main, isPending: isLoading, identifier: "requestApproval.check"
            ) { [weak self] in self?.setNeedsLoad() }, at: 0)
        } else if refusal == nil {
            buttons.insert(PageButton(
                title: String(localized: "Approve with \(method.name)"), image: method == .passcode ? .icon(.statusSignIn) : UIImage(systemName: method.systemImage), meaning: .main,
                isPending: isBusy, identifier: "requestApproval.approve"
            ) { [weak self] in self?.approve() }, at: 0)
        }
        return buttons
    }

    /// The asker's own words, plain, with a bar beside every line of them: deep in a long text it still shows whose they are.
    private func configureAsker(_ cell: SidebarListCell, _ pieces: [String], _ index: Int, identifier: String, isMono: Bool, palette: ThemePalette) {
        guard pieces.indices.contains(index) else { return }
        ListScreen.staticRow(cell, identifier: identifier)
        let text = pieces[index].hasSuffix("\n") ? String(pieces[index].dropLast()) : pieces[index]
        let insets = NSDirectionalEdgeInsets(top: index == 0 ? 12 : 0, leading: 0, bottom: index == pieces.count - 1 ? 12 : 0, trailing: 0)
        cell.contentConfiguration = ControlViewContent(insets: insets) {
            let label = ControlRowViews.label(text, style: isMono ? .footnote : .body, color: palette.ui.fgDim)
            if isMono { label.font = .scaledMonospaced(.footnote) }
            label.lineBreakMode = .byWordWrapping
            let bar = UIView()
            bar.backgroundColor = palette.ui.comment.withAlphaComponent(0.4)
            bar.widthAnchor.constraint(equalToConstant: 3).isActive = true
            return ControlRowViews.stack([bar, label], axis: .horizontal, spacing: 10, alignment: .fill)
        }
    }

    // MARK: - Words

    private static var isLarge: Bool { UIApplication.shared.preferredContentSizeCategory.isAccessibilityCategory }
    private static var changedWords: String { String(localized: "This request changed. Read it again.") }

    private var proof: String {
        method == .passcode ? String(localized: "your passcode") : String(localized: "\(method.name) or your passcode")
    }

    /// `text` in pieces that a row each can draw, which together are all of it: a label of thousands of lines would be higher
    /// than the system draws and show as nothing.
    static func pieces(of text: String, lines maxLines: Int = 30, length maxLength: Int = 1500) -> [String] {
        var pieces: [String] = []
        var piece = "", lines = 0, length = 0
        func end() {
            if !piece.isEmpty { pieces.append(piece) }
            (piece, lines, length) = ("", 0, 0)
        }
        for character in text {
            piece.append(character)
            length += 1
            if character.isNewline { lines += 1 }
            // A long line ends at a blank where it has one.
            if lines == maxLines || length >= maxLength && (character.isWhitespace || length >= maxLength + 100) { end() }
        }
        end()
        return pieces
    }
}
