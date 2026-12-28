import UIKit

/// The open editor under its header: the checkout the file writes to, the
/// conflict banner, a notice line, and `WorkspaceFileEditorViewController`.
///
/// The page owns the editor, its bar items, and the sheets the banner opens
/// (the conflict review and the Use Disk confirmation), because they are all
/// about the editor on screen: it is a view controller and presents them
/// itself. Whoever shows the page only hosts it.
@MainActor
final class DocumentEditEditorPage: UIViewController {
    private let session: WorkspaceFileEditSession
    private let reviewCommentSelectionScope: ReviewCommentSelectionScope?
    /// Applies Use Disk Version to the owner's state, whichever sheet asked.
    private let onUseDisk: @MainActor () -> Void
    private let onTogglePreview: @MainActor () -> Void
    private let makePreview: (String) -> UIViewController
    private let checkoutLabel = UILabel()
    /// The banner's two controls are the page's own sheets.
    private lazy var banner = WorkspaceFileEditBannerView(
        session: session,
        onReview: { [weak self] in self?.presentConflictReview() },
        onUseDisk: { [weak self] in self?.confirmUseDiskVersion() }
    )
    private let noticeLabel = UILabel()
    /// What Done's confirmation calls the document: a file by its own name, a
    /// record's prompt by the subject's word (the page's own title is "Edit"
    /// for a file, which would ask "Save Edit?").
    private let saveConfirmationName: String
    /// The sentence Done's confirmation adds for one of Pi's own files (Pi reads
    /// it for every new session); nil keeps the confirmation to the name.
    private let saveConfirmationMessage: String?
    private weak var saveConfirmation: UIAlertController?
    /// The owner's Done, once this page has asked whatever it must.
    private let onDone: @MainActor () -> Void
    /// Another page opened the document and holds its text: this one closes.
    private let onReplaced: @MainActor () -> Void
    private weak var conflictReview: WorkspaceFileConflictReviewViewController?
    private(set) var isShowingPreview = false
    private var shownStatus: WorkspaceFileEditSession.Status?

    /// Built on first use, so both Done closures can reach this page (`self`)
    /// without a forwarder standing in for it before `super.init`.
    private(set) lazy var editor = WorkspaceFileEditorViewController(
        session: session,
        onDone: { [weak self] in self?.donePressed() },
        onReplaced: { [weak self] in self?.onReplaced() },
        onSaveEmpty: { [weak self] in
            guard let self else { return }
            confirmEmptying(from: self) { [session] in session.saveNow() }
        },
        makePreview: makePreview
    )
    /// The bar's controls; a DEBUG test seam in the file viewer reads them.
    private(set) lazy var barItems = WorkspaceFileEditBarItems(
        wrapKind: { [session] in CodeEditorWrapKind(grammar: CodeEditorHighlightEngine.grammar(forPath: session.identity.path)) },
        onTogglePreview: { [weak self] in self?.onTogglePreview() },
        onDone: { [weak self] in self?.donePressed() }
    )

    init(
        session: WorkspaceFileEditSession,
        checkoutSubtitle: String?,
        reviewCommentSelectionScope: ReviewCommentSelectionScope?,
        onDone: @escaping @MainActor () -> Void,
        onReplaced: @escaping @MainActor () -> Void,
        onTogglePreview: @escaping @MainActor () -> Void,
        makePreview: @escaping (String) -> UIViewController,
        saveConfirmationName: String,
        saveConfirmationMessage: String? = nil,
        onUseDisk: @escaping @MainActor () -> Void
    ) {
        self.session = session
        self.reviewCommentSelectionScope = reviewCommentSelectionScope
        self.onUseDisk = onUseDisk
        self.onTogglePreview = onTogglePreview
        self.makePreview = makePreview
        self.saveConfirmationName = saveConfirmationName
        self.saveConfirmationMessage = saveConfirmationMessage
        self.onDone = onDone
        self.onReplaced = onReplaced
        super.init(nibName: nil, bundle: nil)
        checkoutLabel.text = checkoutSubtitle
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Done, or Vim's `:q`: with Auto-Save off and edits no save covers, ask
    /// first; otherwise just close (the session's own save runs on the way out).
    /// A session that has stopped saving (a conflict, a deleted file, a server
    /// refusal) never asks: its banner and Review are the way out, and a Save
    /// button there would do nothing. A text the person emptied asks whatever
    /// Auto-Save says.
    private func donePressed() {
        let asks = session.needsEmptyConfirmation || (!session.isAutoSaveOn && session.hasUnconfirmedChanges)
        guard asks, !session.status.stopsAutosave else {
            onDone()
            return
        }
        presentSaveConfirmation()
    }

    /// Save, Discard Changes, or Keep Editing. Save writes exactly the buffer on
    /// screen; the sheet points at the bar's Done on iPad (a tap outside it is
    /// Keep Editing, which `onCancel` already handles).
    private func presentSaveConfirmation() {
        guard saveConfirmation == nil else { return }
        let name = saveConfirmationName
        let empties = session.needsEmptyConfirmation
        let confirmation = Confirmation(
            title: session.createsOnFirstSave
                ? String(localized: "Create \(name)?")
                : String(localized: "Save \(name)?"),
            message: empties
                ? [String(localized: "The text is empty. Everything in the file will be removed."), saveConfirmationMessage]
                    .compactMap(\.self).joined(separator: "\n\n")
                : saveConfirmationMessage,
            actionTitle: String(localized: "Save"),
            style: .actionSheet,
            isDestructive: empties,
            cancelTitle: String(localized: "Keep Editing"),
            prefersAction: true,
            actionIdentifier: "workspaceFileEditor.save",
            additionalActions: [
                .init(
                    title: String(localized: "Discard Changes"),
                    identifier: "workspaceFileEditor.discard",
                    style: .destructive,
                    handler: { [weak self] in
                        guard let self else { return }
                        // Refused while a write is in flight: the editor stays
                        // open and its notice says why.
                        if session.discardChanges() { onDone() } else { saveConfirmation = nil }
                    }
                )
            ]
        )
        saveConfirmation = confirmation.present(
            from: self,
            anchor: navigationController?.navigationBar,
            barItem: barItems.done,
            onConfirm: { [weak self] in
                guard let self else { return }
                if empties { session.confirmEmptying() }
                // Nothing was sent (over the limit, or the session stopped
                // saving): the editor stays open, and its banner is what the
                // person reads.
                if session.saveNow() { onDone() } else { saveConfirmation = nil }
            },
            onCancel: { [weak self] in self?.saveConfirmation = nil }
        )
    }

    /// `rightBarButtonItems` order: Done is the trailing-most.
    var barButtons: [UIBarButtonItem] {
        barItems.update(
            status: session.status,
            isShowingPreview: isShowingPreview,
            createsFile: session.createsOnFirstSave
        )
        return barItems.items
    }

    /// A reader with no editor of its own presents this page in a navigation
    /// stack of its own; then the page puts its bar on its own navigation item.
    /// (Embedded in a viewer, the viewer's bar is the one that shows them.)
    /// Not from `updateProperties`: writing bar items during an observation pass
    /// can feed back into layout, so this runs on appearance and on a toggle.
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        installOwnBarItemsIfPresented()
    }

    /// The presenting reader is covered and updates nothing, so the page keeps
    /// its own bar's status current: only the items' faces change here, never
    /// the bar's list of items.
    override func updateProperties() {
        super.updateProperties()
        guard session.status != shownStatus else { return }
        shownStatus = session.status
        _ = barButtons
    }

    private func installOwnBarItemsIfPresented() {
        guard navigationController?.topViewController === self else { return }
        // The status is a symbol here: a custom-view item makes a navigation bar
        // lay out forever (the file viewer's own bar keeps the live status view).
        _ = barButtons
        let items = barItems.navigationItems
        if navigationItem.rightBarButtonItems?.elementsEqual(items, by: ===) != true {
            navigationItem.rightBarButtonItems = items
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let header = UIStackView()
        header.axis = .vertical
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)

        checkoutLabel.font = .preferredFont(forTextStyle: .caption1)
        checkoutLabel.lineBreakMode = .byTruncatingMiddle
        checkoutLabel.adjustsFontForContentSizeCategory = true
        checkoutLabel.accessibilityIdentifier = "workspace-file-editor.checkout"
        let checkoutRow = Self.padded(checkoutLabel, horizontal: 12, vertical: 4)
        checkoutRow.isHidden = (checkoutLabel.text ?? "").isEmpty
        header.addArrangedSubview(checkoutRow)

        header.addArrangedSubview(banner)

        noticeLabel.font = .preferredFont(forTextStyle: .footnote)
        noticeLabel.adjustsFontForContentSizeCategory = true
        noticeLabel.numberOfLines = 0
        noticeLabel.text = notice
        let noticeRow = Self.padded(noticeLabel, horizontal: 8, vertical: 8)
        noticeRow.isHidden = notice == nil
        header.addArrangedSubview(noticeRow)

        addChild(editor)
        editor.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(editor.view)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: safe.topAnchor),
            header.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            editor.view.topAnchor.constraint(equalTo: header.bottomAnchor),
            editor.view.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            editor.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            editor.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
        ])
        editor.didMove(toParent: self)
    }

    /// The owner's word on what it could not do, under the banner.
    var notice: String? {
        didSet {
            guard notice != oldValue else { return }
            noticeLabel.text = notice
            noticeLabel.superview?.isHidden = notice == nil
        }
    }

    /// Repaints the header for the theme and refreshes the checkout line.
    func apply(palette: ThemePalette, checkoutSubtitle: String?) {
        banner.update(palette: palette)
        checkoutLabel.text = checkoutSubtitle
        checkoutLabel.textColor = palette.ui.comment
        checkoutLabel.superview?.isHidden = (checkoutSubtitle ?? "").isEmpty
        noticeLabel.textColor = palette.ui.comment
        editor.setShowingPreview(isShowingPreview)
    }

    /// Preview shows the current draft in the reader instead of the text view.
    func togglePreview() {
        isShowingPreview.toggle()
        editor.setShowingPreview(isShowingPreview)
        // The Preview item's own title flips with it.
        installOwnBarItemsIfPresented()
    }

    /// Hands the editor's live buffer to the session and closes the sheet it
    /// opened, before the page goes away.
    func finishEditing() {
        closeConflictReview()
        editor.finishEditing()
    }

    var mayDiscardWork: Bool { session.mayDiscardChanges() }

    func discardWork() { session.discardChanges() }

    var wordsAreSaved: Bool { !session.hasUnsavedChanges }

    // MARK: The banner's sheets

    func presentConflictReview() {
        guard conflictReview == nil else { return }
        let review = WorkspaceFileConflictReviewViewController(
            session: session,
            filePath: session.identity.path,
            reviewCommentSelectionScope: reviewCommentSelectionScope,
            onUseDisk: { [weak self] in self?.confirmUseDiskVersion() },
            onReplace: { [weak self] in self?.replaceDiskVersion() },
            onClose: { [weak self] in self?.closeConflictReview() }
        )
        conflictReview = review
        Router.present(
            review,
            presentation: .sheet.inNavigation(),
            from: self,
            onDismiss: { [weak self] in self?.conflictReview = nil }
        )
    }

    /// Replace Disk Version writes the person's text, and asks first when that
    /// text is empty and the file is not.
    private func replaceDiskVersion() {
        guard session.needsEmptyConfirmation, let conflictReview else {
            session.replaceDiskVersion()
            closeConflictReview()
            return
        }
        confirmEmptying(from: conflictReview) { [weak self] in
            self?.session.replaceDiskVersion()
            self?.closeConflictReview()
        }
    }

    private func confirmEmptying(from presenter: UIViewController, then write: @escaping () -> Void) {
        Confirmation(
            title: String(localized: "Empty \(saveConfirmationName)?"),
            message: String(localized: "The text is empty. Everything in the file will be removed."),
            actionTitle: String(localized: "Empty File"),
            style: .alert,
            actionIdentifier: "workspaceFileEditor.emptyConfirm"
        ).present(from: presenter, anchor: nil) { [session] in
            session.confirmEmptying()
            write()
        }
    }

    /// Use Disk Version, from the banner or from Review Changes over it: one
    /// question before the person's text goes.
    func confirmUseDiskVersion() {
        Confirmation(
            title: String(localized: "Use Disk Version?"),
            message: String(localized: "Your unsaved edits to this file will be discarded."),
            actionTitle: String(localized: "Discard My Edits"),
            style: .alert,
            actionIdentifier: "workspace-file-editor.use-disk.confirm"
        ).present(from: conflictReview ?? self, anchor: nil) { [weak self] in
            self?.closeConflictReview()
            self?.onUseDisk()
        }
    }

    private func closeConflictReview() {
        guard let conflictReview else { return }
        self.conflictReview = nil
        if conflictReview.presentingViewController != nil {
            Router.finish(conflictReview)
        }
    }

    private static func padded(_ content: UIView, horizontal: CGFloat, vertical: CGFloat) -> UIView {
        let container = UIView()
        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: vertical),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -vertical),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: horizontal),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -horizontal),
        ])
        return container
    }
}
