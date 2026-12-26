import UIKit

enum ReviewCommentStashChrome {
    case sheet
    case drawer
}

// MARK: - List

/// The staged comments, oldest first, one row each: location, Edit and
/// Remove, the selected text, and the body (which also edits). Rows sit
/// flush in the drawer and 16pt in from the sheet's edges.
final class ReviewCommentStashListView: UIView {
    var onRequestEdit: ((ReviewComment) -> Void)?
    var onDelete: ((ReviewComment) -> Void)?
    /// Off while the comments are being sent: a row can then be neither edited nor removed.
    var actionsEnabled = true {
        didSet {
            guard actionsEnabled != oldValue else { return }
            for row in rows { row.actionsEnabled = actionsEnabled }
        }
    }

    private let chrome: ReviewCommentStashChrome
    private let stack = UIStackView()
    private var rows: [ReviewCommentStashRowView] = []
    private var shown: [ReviewComment] = []
    private var shownTheme: ThemeID?

    init(chrome: ReviewCommentStashChrome) {
        self.chrome = chrome
        super.init(frame: .zero)
        stack.axis = .vertical
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(comments: [ReviewComment], themeID: ThemeID) {
        let sorted = comments.sorted { $0.createdAt < $1.createdAt }
        guard sorted != shown || shownTheme != themeID else { return }
        shown = sorted
        shownTheme = themeID
        let palette = themeID.palette
        for view in stack.arrangedSubviews { view.removeFromSuperview() }
        rows = []
        let inset: CGFloat = chrome == .drawer ? 0 : 16
        for (index, comment) in sorted.enumerated() {
            let row = ReviewCommentStashRowView(comment: comment, among: comments, palette: palette)
            row.onEdit = { [weak self] in self?.onRequestEdit?(comment) }
            row.onDelete = { [weak self] in self?.onDelete?(comment) }
            row.actionsEnabled = actionsEnabled
            rows.append(row)
            stack.addArrangedSubview(Self.padded(row, horizontal: inset, vertical: 4))
            if index < sorted.count - 1 {
                let divider = UIView()
                divider.backgroundColor = UIColor.separator
                divider.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale)).isActive = true
                stack.addArrangedSubview(Self.padded(divider, horizontal: 0, leading: inset))
            }
        }
    }

    private static func padded(
        _ view: UIView,
        horizontal: CGFloat,
        leading: CGFloat? = nil,
        vertical: CGFloat = 0
    ) -> UIView {
        let box = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: box.topAnchor, constant: vertical),
            view.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -vertical),
            view.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: leading ?? horizontal),
            view.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -horizontal),
        ])
        return box
    }
}

private final class ReviewCommentStashRowView: UIView {
    var onEdit: (() -> Void)?
    var onDelete: (() -> Void)?
    private var actions: [UIControl] = []
    var actionsEnabled = true {
        didSet { for action in actions { action.isEnabled = actionsEnabled } }
    }

    init(comment: ReviewComment, among comments: [ReviewComment], palette: ThemePalette) {
        super.init(frame: .zero)
        // The type of the card the comment becomes once sent (`PromptContextCardView`).
        let icon = UIImageView(image: UIImage.scaledSymbol("text.bubble.fill", style: .footnote, weight: .semibold, color: palette.ui.cyan))
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let location = UILabel()
        location.font = comment.stashLocationFont
        location.adjustsFontForContentSizeCategory = true
        location.textColor = palette.ui.comment
        location.numberOfLines = 2
        location.lineBreakMode = comment.reference.displayPath == nil ? .byTruncatingTail : .byTruncatingMiddle
        location.text = ReviewCommentStashLocation.compactText(for: comment, among: comments)
        location.accessibilityLabel = ReviewCommentStashLocation.completeText(for: comment)
        location.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let edit = Self.iconButton("pencil", color: palette.ui.blue, label: "Edit review comment")
        edit.addAction(UIAction { [weak self] _ in self?.onEdit?() }, for: .touchUpInside)
        let delete = Self.iconButton("trash", color: palette.ui.red, label: "Remove review comment")
        delete.addAction(UIAction { [weak self] _ in self?.onDelete?() }, for: .touchUpInside)
        let header = UIStackView(arrangedSubviews: [icon, location, edit, delete])
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = 8

        let stack = UIStackView(arrangedSubviews: [header])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 10
        if let selectedText = comment.stashSelectedText {
            let selected = UILabel()
            selected.font = comment.stashSelectedTextFont
            selected.adjustsFontForContentSizeCategory = true
            selected.textColor = palette.ui.fgDim
            selected.numberOfLines = 3
            selected.text = selectedText
            let well = UIView()
            well.backgroundColor = palette.ui.bgHighlight.withAlphaComponent(0.55)
            well.layer.cornerRadius = 10
            well.layer.cornerCurve = .continuous
            selected.translatesAutoresizingMaskIntoConstraints = false
            well.addSubview(selected)
            NSLayoutConstraint.activate([
                selected.topAnchor.constraint(equalTo: well.topAnchor, constant: 8),
                selected.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -8),
                selected.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 10),
                selected.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -10),
            ])
            stack.addArrangedSubview(well)
        }
        // A label in a plain control: a configured button's title clipped the
        // first glyph of each line at its leading edge.
        let body = UIControl()
        let bodyText = UILabel()
        bodyText.text = comment.body
        bodyText.font = AppFont.messageBody
        bodyText.textColor = palette.ui.fg
        bodyText.numberOfLines = 0
        bodyText.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(bodyText)
        NSLayoutConstraint.activate([
            bodyText.topAnchor.constraint(equalTo: body.topAnchor),
            bodyText.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            bodyText.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            bodyText.trailingAnchor.constraint(equalTo: body.trailingAnchor),
        ])
        body.isAccessibilityElement = true
        body.accessibilityTraits = .button
        body.accessibilityLabel = "Edit review comment"
        body.accessibilityValue = comment.body
        body.addAction(UIAction { [weak self] _ in self?.onEdit?() }, for: .touchUpInside)
        stack.addArrangedSubview(body)
        actions = [edit, delete, body]

        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private static func iconButton(_ symbol: String, color: UIColor, label: String) -> UIButton {
        let button = UIButton(type: .custom)
        button.setImage(UIImage.scaledSymbol(symbol, style: .caption1, weight: .semibold, color: color), for: .normal)
        button.accessibilityLabel = label
        button.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
        ])
        return button
    }
}

// MARK: - Sheet

/// The sheet's way to send what is staged: the terminal's Send, or the chat the comments
/// were staged from (`ChatReviewCommentsController.sendStaged`). `title` is read on every
/// pass of the sheet, so it follows what a tap would do now. `perform` gets the sheet, to
/// present over and confirm from, and answers nil once the comments are on their way: the
/// sheet then closes. Otherwise it answers why not; the sheet shows it and the comments stay.
struct ReviewCommentStashSendAction {
    let title: () -> String
    let perform: (_ sheet: UIViewController) async -> String?
}

/// The staged review comments in a sheet, at the root of a router navigation
/// controller (`.inNavigation()`): the list, or one comment's editor in its
/// place. It reads the stash live, so edits and removals show while it is up.
final class ReviewCommentStashViewController: UIViewController, UITextViewDelegate {
    private let stash: any ReviewCommentStashHandling
    private let onClose: () -> Void
    private let send: ReviewCommentStashSendAction?
    private var editingComment: ReviewComment?

    private let scrollView = UIScrollView()
    private let list = ReviewCommentStashListView(chrome: .sheet)
    /// The empty stash: never loading, so it starts as the state it shows.
    private let empty = UIContentUnavailableView(loadState: ReviewCommentStashViewController.emptyState)

    private static let emptyState = LoadState.empty(
        title: String(localized: "No Staged Review Comments"),
        systemImage: "text.bubble",
        message: String(localized: "Comments you add from selected text will appear here before you send them.")
    )
    private let editor = ReviewCommentStashViewController.makeEditorList()
    private let commentText = UITextView()
    private let errorLabel = UILabel()
    /// Why the last Send did not go, above the list; hidden otherwise.
    private let sendErrorLabel = UILabel()
    private var isSending = false
    private lazy var saveItem: UIBarButtonItem = {
        let item = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.save() })
        item.style = .prominent
        item.accessibilityLabel = "Save"
        return item
    }()
    private lazy var editorRowRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, IndexPath> { [weak self] cell, indexPath, _ in
        self?.configureEditorRow(cell, at: indexPath)
    }
    private lazy var editorHeaderRegistration = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
        elementKind: UICollectionView.elementKindSectionHeader
    ) { [weak self] header, _, indexPath in self?.configureEditorHeader(header, at: indexPath) }
    private lazy var cancelItem: UIBarButtonItem = {
        let item = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.endEditing()
        })
        item.accessibilityLabel = "Cancel"
        return item
    }()
    private lazy var sendItem: UIBarButtonItem = {
        let item = UIBarButtonItem()
        item.style = .prominent
        item.accessibilityIdentifier = "reviewComments.stash.send"
        return item
    }()
    /// In Send's place while the comments are on their way, as other sheets show a save.
    private lazy var sendingItem: UIBarButtonItem = {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        spinner.accessibilityLabel = "Sending"
        let item = UIBarButtonItem(customView: spinner)
        item.accessibilityIdentifier = "reviewComments.stash.sending"
        return item
    }()
    private lazy var closeItem: UIBarButtonItem = {
        let item = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.onClose()
        })
        item.accessibilityLabel = "Close"
        return item
    }()

    /// `editing` opens straight on that comment's editor. `send` adds Send beside the
    /// list; without it the sheet only edits and removes.
    init(
        stash: any ReviewCommentStashHandling,
        editing: ReviewComment? = nil,
        send: ReviewCommentStashSendAction? = nil,
        onClose: @escaping () -> Void
    ) {
        self.stash = stash
        editingComment = editing
        self.send = send
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        // One sheet per open: every caller makes a new controller.
        Telemetry.record(AppFeatureOpen(feature: .reviewCommentStash))
        navigationItem.largeTitleDisplayMode = .never
        list.onRequestEdit = { [weak self] in self?.beginEditing($0) }
        list.onDelete = { [weak self] comment in
            // A comment on its way can no longer be taken back.
            guard let self, !self.isSending else { return }
            Task {
                await self.stash.delete(comment)
                guard self.stash.stagedComments.contains(where: { $0.id == comment.id }) else { return }
                self.sendErrorLabel.text = String(localized: "The comment wasn\u{2019}t removed. Try again.")
                self.setNeedsUpdateProperties()
            }
        }
        scrollView.alwaysBounceVertical = false
        for label in [errorLabel, sendErrorLabel] {
            label.font = .preferredFont(forTextStyle: .caption1)
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
        }
        sendErrorLabel.accessibilityIdentifier = "reviewComments.stash.sendError"
        let sendErrorRow = UIView()
        sendErrorRow.isHidden = true
        sendErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        sendErrorRow.addSubview(sendErrorLabel)
        NSLayoutConstraint.activate([
            sendErrorLabel.topAnchor.constraint(equalTo: sendErrorRow.topAnchor, constant: 8),
            sendErrorLabel.bottomAnchor.constraint(equalTo: sendErrorRow.bottomAnchor),
            sendErrorLabel.leadingAnchor.constraint(equalTo: sendErrorRow.leadingAnchor, constant: 16),
            sendErrorLabel.trailingAnchor.constraint(equalTo: sendErrorRow.trailingAnchor, constant: -16),
        ])
        let listPage = UIStackView(arrangedSubviews: [sendErrorRow, list])
        listPage.axis = .vertical
        listPage.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(listPage)

        // Registrations exist before the list asks for a cell.
        _ = (editorRowRegistration, editorHeaderRegistration)
        editor.dataSource = self
        editor.keyboardDismissMode = .interactive
        commentText.font = .preferredFont(forTextStyle: .body)
        commentText.adjustsFontForContentSizeCategory = true
        commentText.backgroundColor = .clear
        commentText.accessibilityLabel = "Review comment text"
        commentText.delegate = self
        commentText.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

        // The editor ends at the keyboard, so the comment field scrolls clear of it.
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        for page in [scrollView, empty, editor] as [UIView] {
            page.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(page)
            NSLayoutConstraint.activate([
                page.topAnchor.constraint(equalTo: view.topAnchor),
                page.bottomAnchor.constraint(
                    equalTo: page === editor ? view.keyboardLayoutGuide.topAnchor : view.bottomAnchor
                ),
                page.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                page.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            listPage.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            listPage.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -12),
            listPage.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            listPage.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            listPage.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
        ])
        if let editingComment { showEditor(for: editingComment) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if editingComment != nil { commentText.becomeFirstResponder() }
    }

    private var themeID: ThemeID {
        AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()
    }

    private var palette: ThemePalette { themeID.palette }

    /// Observation re-runs this when the staged comments or the theme change.
    override func updateProperties() {
        super.updateProperties()
        let themeID = themeID
        let palette = themeID.palette
        let comments = stash.stagedComments
        let background = palette.ui.bg
        view.backgroundColor = background
        scrollView.backgroundColor = background
        empty.configuration = UIContentUnavailableConfiguration.loadState(
            Self.emptyState,
            palette: palette,
            background: background
        )
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = background
        appearance.shadowColor = .clear
        navigationItem.standardAppearance = appearance
        navigationItem.scrollEdgeAppearance = appearance
        navigationItem.compactAppearance = appearance
        list.apply(comments: comments, themeID: themeID)
        list.actionsEnabled = !isSending
        errorLabel.textColor = palette.ui.red
        sendErrorLabel.textColor = palette.ui.red
        sendErrorLabel.superview?.isHidden = sendErrorLabel.text == nil
        // The theme's accent, as the app root's SwiftUI tint gave the sheet.
        view.tintColor = palette.ui.blue
        for item in [cancelItem, closeItem] { item.tintColor = palette.ui.blue }

        let isEditing = editingComment != nil
        title = isEditing ? "Edit Comment" : ReviewCommentStripChrome.stashTitle(count: comments.count)
        editor.isHidden = !isEditing
        scrollView.isHidden = isEditing || comments.isEmpty
        empty.isHidden = isEditing || !comments.isEmpty
        navigationItem.leftBarButtonItem = isEditing ? cancelItem : closeItem
        if isEditing {
            navigationItem.rightBarButtonItem = saveItem
        } else if let send, !comments.isEmpty {
            // The action carries the title: a bar item built from one draws its title.
            sendItem.primaryAction = UIAction(title: send.title()) { [weak self] _ in self?.performSend() }
            navigationItem.rightBarButtonItem = isSending ? sendingItem : sendItem
        } else {
            navigationItem.rightBarButtonItem = nil
        }
        if isEditing { updateSaveEnabled() }
    }

    // MARK: Sending

    /// One send at a time: a spinner holds Send's place and the rows cannot be edited or
    /// removed until the answer, then the sheet closes or shows why the comments stayed.
    private func performSend() {
        guard let send, !isSending else { return }
        isSending = true
        sendErrorLabel.text = nil
        setNeedsUpdateProperties()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let failure = await send.perform(self)
            self.isSending = false
            if let failure {
                self.sendErrorLabel.text = failure
                UIAccessibility.post(notification: .announcement, argument: failure)
                self.setNeedsUpdateProperties()
            } else {
                self.onClose()
            }
        }
    }

    // MARK: Editing

    private func beginEditing(_ comment: ReviewComment) {
        // An edit made now would be lost when the sent comments clear.
        guard !isSending else { return }
        showEditor(for: comment)
        commentText.becomeFirstResponder()
    }

    private func showEditor(for comment: ReviewComment) {
        editingComment = comment
        commentText.text = comment.body
        errorLabel.text = nil
        editor.reloadData()
        setNeedsUpdateProperties()
    }

    private func endEditing() {
        view.endEditing(true)
        editingComment = nil
        editor.reloadData()
        setNeedsUpdateProperties()
    }

    private var trimmedBody: String {
        (commentText.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func updateSaveEnabled() {
        saveItem.isEnabled = !trimmedBody.isEmpty && trimmedBody != editingComment?.body
    }

    func textViewDidChange(_ textView: UITextView) {
        updateSaveEnabled()
    }

    private func save() {
        guard let comment = editingComment else { return }
        guard !trimmedBody.isEmpty else {
            showError("Review comment body is required.")
            return
        }
        guard trimmedBody != comment.body else {
            endEditing()
            return
        }
        let body = trimmedBody
        Task {
            if await stash.update(comment, body: body) == nil {
                endEditing()
            } else {
                showError("Could not save the review comment.")
            }
        }
    }

    /// Adds or refreshes only the error row: reloading the list would take
    /// the keyboard from the comment field.
    private func showError(_ message: String) {
        let hadError = errorLabel.text != nil
        errorLabel.text = message
        guard let section = editorSections.firstIndex(of: .comment) else { return }
        let row = IndexPath(item: 1, section: section)
        if hadError {
            editor.reconfigureItems(at: [row])
        } else {
            editor.insertItems(at: [row])
        }
    }
}

// MARK: Editor list

extension ReviewCommentStashViewController: UICollectionViewDataSource {
    fileprivate enum EditorSection {
        case location, selectedText, comment
    }

    private var editorSections: [EditorSection] {
        guard let editingComment else { return [] }
        return editingComment.stashSelectedText == nil ? [.location, .comment] : [.location, .selectedText, .comment]
    }

    static func makeEditorList() -> UICollectionView {
        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.headerMode = .supplementary
        let list = UICollectionView(
            frame: .zero,
            collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration)
        )
        list.allowsSelection = false
        return list
    }

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        editorSections.count
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        editorSections[section] == .comment && errorLabel.text != nil ? 2 : 1
    }

    func collectionView(
        _ collectionView: UICollectionView,
        viewForSupplementaryElementOfKind kind: String,
        at indexPath: IndexPath
    ) -> UICollectionReusableView {
        collectionView.dequeueConfiguredReusableSupplementary(using: editorHeaderRegistration, for: indexPath)
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(using: editorRowRegistration, for: indexPath, item: indexPath)
    }

    fileprivate func configureEditorHeader(_ header: UICollectionViewListCell, at indexPath: IndexPath) {
        var content = UIListContentConfiguration.header()
        content.text = switch editorSections[indexPath.section] {
        case .location: "Location"
        case .selectedText: "Selected Text"
        case .comment: "Comment"
        }
        header.contentConfiguration = content
    }

    fileprivate func configureEditorRow(_ cell: UICollectionViewListCell, at indexPath: IndexPath) {
        // Rows embed their own views; a reused cell drops the previous row's.
        cell.contentConfiguration = nil
        for view in cell.contentView.subviews { view.removeFromSuperview() }
        let palette = palette
        guard let editing = editingComment else { return }
        switch editorSections[indexPath.section] {
        case .location:
            var content = UIListContentConfiguration.cell()
            content.text = ReviewCommentStashLocation.completeText(for: editing)
            content.textProperties.font = editing.stashLocationFont
            content.textProperties.color = palette.ui.comment
            cell.contentConfiguration = content
        case .selectedText:
            let text = UITextView()
            text.isEditable = false
            text.isScrollEnabled = false
            text.backgroundColor = .clear
            // The list row's text inset, as a plain text row gets.
            text.textContainerInset = UIEdgeInsets(top: 11, left: 0, bottom: 11, right: 0)
            text.textContainer.lineFragmentPadding = 0
            text.font = editing.stashSelectedTextFont
            text.adjustsFontForContentSizeCategory = true
            text.textColor = palette.ui.fgDim
            text.text = editing.stashSelectedText
            embed(text, in: cell)
        case .comment where indexPath.item == 0:
            embed(commentText, in: cell)
        case .comment:
            embed(errorLabel, in: cell)
        }
    }

    private func embed(_ content: UIView, in cell: UICollectionViewListCell) {
        content.removeFromSuperview()
        content.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(content)
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: margins.topAnchor),
            content.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        ])
    }
}

extension ReviewComment {
    /// A path is code; a chat message's start or a source name is prose.
    @MainActor fileprivate var stashLocationFont: UIFont {
        reference.displayPath == nil ? UIFont.scaled(.footnote) : UIFont.scaledMonospaced(.footnote)
    }

    /// Monospaced only when the sent card draws the selection as code.
    @MainActor fileprivate var stashSelectedTextFont: UIFont {
        PromptContextItem(comment: self).quoteCodeLanguage == nil
            ? UIFont.scaled(.footnote)
            : UIFont.scaledMonospaced(.footnote)
    }

    fileprivate var stashSelectedText: String? {
        guard let text = reference.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }
}
