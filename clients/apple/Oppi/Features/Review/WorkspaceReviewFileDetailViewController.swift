import UIKit

enum WorkspaceReviewFileRenderer: Equatable {
    case review
    case workspaceFile
}

enum WorkspaceReviewFileRenderingPolicy {
    static func renderer(for path: String, status: String? = nil) -> WorkspaceReviewFileRenderer {
        if status?.trimmingCharacters(in: .whitespacesAndNewlines) == "D" {
            return .review
        }
        return RendererRegistry.fileRenderer(for: ContentFormat(path: path)) == nil ? .review : .workspaceFile
    }
}

enum WorkspaceReviewFileNavigationPolicy {
    static func navigationFiles(_ files: [WorkspaceReviewFile]) -> [WorkspaceReviewFile] {
        var seen: Set<String> = []
        return files.filter { file in
            seen.insert(file.path).inserted
        }
    }

    static func adjacentFile(
        in files: [WorkspaceReviewFile],
        currentPath: String,
        direction: FileBrowserNavigationDirection
    ) -> WorkspaceReviewFile? {
        let files = navigationFiles(files)
        guard let currentIndex = files.firstIndex(where: { $0.path == currentPath }) else { return nil }
        let targetIndex: Int
        switch direction {
        case .previous:
            targetIndex = currentIndex - 1
        case .next:
            targetIndex = currentIndex + 1
        }
        guard files.indices.contains(targetIndex) else { return nil }
        return files[targetIndex]
    }
}

enum WorkspaceReviewFileDetailPhase: Equatable {
    case loading
    case unavailable(String)
    case loaded(WorkspaceReviewDiffResponse)

    static func resolve(
        diff: WorkspaceReviewDiffResponse?,
        error: String?
    ) -> Self {
        if let diff {
            return .loaded(diff)
        }
        if let error {
            return .unavailable(error)
        }
        return .loading
    }
}

/// One changed file of a workspace: its header, Changes (the diff) and File
/// (the current bytes in this checkout, editable) tabs, previous/next across
/// the review's files (bar items, as in the file viewer), a file list (an
/// attached leaf in regular width, or, hosted in an attached leaf's own panel
/// navigation, pushed there with a back button to this screen), sharing, and prompt templates that start a
/// session about the file. Hosted in a panel, a started session's chat goes
/// to `pushChat`, which closes the leaf and pushes the chat beside it.
///
/// A new file shows its current bytes; a deleted one only its diff and is
/// never recreated. While the File tab's editor is open it owns the bar, the
/// tabs and file navigation hide, and Done reloads the diff once the save lands.
@MainActor
final class WorkspaceReviewFileDetailViewController: UIViewController {
    struct Configuration {
        let workspaceId: String
        let selectedSessionId: String?
        let file: WorkspaceReviewFile
        /// Opened from the files the chat's own edits touched: Changes shows those edits, with comments staged here.
        var showsSessionEdits = false
        var worktreeId: String? = nil
        var serverId: String? = nil
        var reviewCommentSelectionScope: ReviewCommentSelectionScope? = nil
        var navigationFiles: [WorkspaceReviewFile] = []
        var allowsHorizontalBackSwipe = true
        /// Session-file pushes already sit in chat's Files panel. The list
        /// stays on the adjacent-file controls there. Sheets and the
        /// screenshot host keep the attached leaf.
        var showsFileListInspector = true
    }

    private enum DetailTab: Int, CaseIterable {
        case diff
        case current

        var title: String {
            switch self {
            case .diff: String(localized: "Changes")
            case .current: String(localized: "File")
            }
        }
    }

    /// What the page shows; a new key replaces the mounted content.
    private struct MountKey: Equatable {
        enum Body: Equatable {
            case loading
            case unavailable(String)
            case currentFile
            case deletedDiff
            case tabs(DetailTab)
            /// No text diff (binary): the file itself, at HEAD and in the working tree.
            case nonText([NonTextDiffSides.Side])
        }

        let path: String
        let body: Body
    }

    let configuration: Configuration
    /// The sheet's close control, for a review presented as a sheet. Nil
    /// while `hostedInPanel`: the panel's navigation draws the back button.
    var onClose: (() -> Void)? {
        didSet { setNeedsUpdateProperties() }
    }
    /// This screen is itself pushed in an attached leaf's panel navigation
    /// (the Git panel's file review at regular width): its file list pushes
    /// there too, instead of this screen's own leaf.
    private let hostedInPanel: Bool
    /// Where a started session's chat goes; nil pushes it onto this screen's
    /// own stack.
    private let pushChat: ((UIViewController) -> Void)?
    /// The lock of the Git page it was opened from; nil where the opener's own lock takes this screen along.
    private let lockTarget: ScopedLockTarget?
    private var lockCover: ScopedLockCoverViewController?

    private let connection: ServerConnection
    /// Read from the connection at each load, so a review file opened while
    /// the server is still connecting loads once its client arrives.
    private var apiClient: APIClient? { connection.apiClient }
    private var diffFailedWithoutClient = false
    private let appNavigation: SceneNavigation

    private var activeFile: WorkspaceReviewFile? {
        didSet { setNeedsUpdateProperties() }
    }
    /// Nil until the person picks one: a new file then opens on File, any other on Changes.
    private var selectedTab: DetailTab? {
        didSet { setNeedsUpdateProperties() }
    }
    private var shownTab: DetailTab { selectedTab ?? (isNewFile ? .current : .diff) }
    private var diff: WorkspaceReviewDiffResponse? {
        didSet { setNeedsUpdateProperties() }
    }
    private var error: String? {
        didSet { setNeedsUpdateProperties() }
    }
    private var launchActionInFlightTitle: String? {
        didSet { setNeedsUpdateProperties() }
    }
    private var quickActionOptions: [WorkspaceQuickActionOption] = []
    private var isLoadingQuickActions = false
    /// The current-bytes reader has its text editor open.
    private var isEditingCurrentFile = false {
        didSet { setNeedsUpdateProperties() }
    }
    /// Bumped when an edit ends so Changes reloads once the save lands.
    private var diffRevision = 0 {
        didSet { if diffRevision != oldValue { restartDiffLoad() } }
    }
    /// Survives a fold. Compact hides the list; regular shows it again.
    private var showsFileListColumn = true {
        didSet { setNeedsUpdateProperties() }
    }
    private var isOnScreen = false
    private var diffTask: Task<Void, Never>?
    private var quickActionTask: Task<Void, Never>?

    // Views.
    private let transitionView = UIView()
    private let pageView = UIView()
    private var mountedKey: MountKey?
    private var mountedChildren: [UIViewController] = []
    private var tabs: UISegmentedControl?
    private var divider: UIView?
    private var diffReader: DiffReaderView?
    private var summary: ReviewFileSummaryBarView?
    private(set) var currentFileViewer: FileViewerViewController?
    /// The file itself for a diff with no text; its viewer's Share joins the bar.
    private var nonTextPreview: NonTextDiffPreviewViewController?
    /// The viewer whose bar offers join this screen's: the File tab's, or the
    /// shown version of a file with no text diff.
    private var barViewer: FileViewerViewController? {
        currentFileViewer ?? nonTextPreview?.viewer
    }
    private var backSwipe: HorizontalBackSwipeGestureInstaller?
#if DEBUG
    private var motionMarker: FileMotionDebugMarker?
#endif
    /// "Starting new session…" or a template's progress over the review.
    private let progressPanel = FloatingProgressPanel(borderWidth: 1)
    /// The screen's one bar: Share, the diff's Viewing Options, the previous
    /// and next file, and the File tab viewer's actions, placed by the
    /// person's Reader Bar layout like any file reader's.
    private let readerBar = ReaderBar()
    private lazy var previousFileItem = makeAdjacentItem(.previous)
    private lazy var nextFileItem = makeAdjacentItem(.next)
    private let stashButton = ReviewCommentStashFloatingButton()
    private lazy var fileListLeaf = AttachedLeafController(screen: self)
    private weak var fileList: ReviewFileListViewController?

    // Bar items, kept while their inputs hold.
    private lazy var closeItem: UIBarButtonItem = {
        let mode = FullScreenViewerNavigationChrome.DismissMode.modal
        let item = UIBarButtonItem(
            image: UIImage(systemName: mode.systemImageName),
            primaryAction: UIAction { [weak self] _ in self?.onClose?() }
        )
        item.accessibilityLabel = mode.accessibilityLabel
        return item
    }()
    private lazy var showFilesItem: UIBarButtonItem = {
        let item = UIBarButtonItem(
            title: String(localized: "Files"),
            image: UIImage(systemName: "list.bullet"),
            primaryAction: UIAction { [weak self] _ in self?.openFileList() }
        )
        item.accessibilityIdentifier = "review-file.list.show"
        return item
    }()

    /// Shows the file list: this screen's own attached leaf beside it, or
    /// else pushed on this screen's stack (a panel's, or a wide modal's) with
    /// a back button to this screen.
    private func openFileList() {
        guard pushesFileList else {
            showsFileListColumn = true
            return
        }
        let files = WorkspaceReviewFileNavigationPolicy.navigationFiles(configuration.navigationFiles)
        var screen: ReviewFileListViewController?
        let list = ReviewFileListViewController(
            files: files,
            currentPath: currentFile.path,
            hostedInPanel: true,
            lockTarget: lockTarget,
            onSelect: { [weak self] file in
                guard let self else { return }
                if let screen { Router.finish(screen) }
                self.selectReviewFile(file)
            },
            onHide: {}
        )
        screen = list
        fileList = list
        Router.push(list, from: self)
    }
    private var shareItem: UIBarButtonItem?
    private var shareItemKey: ShareKey?

    /// What the share item shares: the shown tab of this file's diff.
    private struct ShareKey: Equatable {
        let path: String
        let tab: DetailTab
        let diff: WorkspaceReviewDiffResponse
    }

    init(
        configuration: Configuration,
        connection: ServerConnection,
        navigation: SceneNavigation,
        hostedInPanel: Bool = false,
        lockTarget: ScopedLockTarget? = nil,
        pushChat: ((UIViewController) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.connection = connection
        self.appNavigation = navigation
        self.hostedInPanel = hostedInPanel
        self.lockTarget = lockTarget
        self.pushChat = pushChat
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
        // Pushed (a Git column or pane), Files sits beside the stack's Back
        // instead of replacing it, which left no way back to the Git list.
        navigationItem.leftItemsSupplementBackButton = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Derived state

    var currentFile: WorkspaceReviewFile {
        activeFile ?? configuration.file
    }

    private var reviewCommentSelectionContext: ReviewCommentSelectionContext? {
        configuration.reviewCommentSelectionScope?.makeContext(
            sessionId: configuration.selectedSessionId,
            sourceLabel: currentFile.path.lastPathComponentForDisplay,
            filePath: currentFile.path
        )
    }

    /// The comments this diff shares with the server's own page; nil where they are staged on this device.
    private var sharedReview: SharedReview? {
        configuration.reviewCommentSelectionScope == nil || configuration.showsSessionEdits ? nil : connection.sharedReview(configuration.selectedSessionId)
    }

    private var currentRenderer: WorkspaceReviewFileRenderer {
        WorkspaceReviewFileRenderingPolicy.renderer(for: currentFile.path, status: currentFile.status)
    }

    /// Whether the file is brand-new (added or untracked): no prior content to diff against.
    private var isNewFile: Bool {
        let status = currentFile.status.trimmingCharacters(in: .whitespaces)
        return status == "A" || status == "??"
    }

    /// Whether the file was deleted: no current content to display.
    private var isDeletedFile: Bool {
        currentFile.status.trimmingCharacters(in: .whitespaces) == "D"
    }

    private var parentOwnsBackSwipe: Bool {
        guard currentRenderer == .review else { return false }
        guard let diff else { return true }
        if isDeletedFile { return diff.hunks.isEmpty }
        // The current-bytes reader owns its own back swipe.
        if isNewFile, sharedReview == nil { return false }
        switch shownTab {
        case .diff:
            return diff.hunks.isEmpty
        case .current:
            return false
        }
    }

    private var horizontalBackSwipeAction: (@MainActor @Sendable () -> Void)? {
        guard configuration.allowsHorizontalBackSwipe, !isEditingCurrentFile else { return nil }
        return { [weak self] in self?.navigateBack() }
    }

    /// Whether the review offers a file list at all: more than one file to
    /// switch between, and a panel to push it into, room for its own
    /// attached leaf, or a wide stack outside any pane host (a modal) to
    /// push it onto. A compact screen keeps the previous and next buttons.
    private var showsFileListEntry: Bool {
        configuration.showsFileListInspector
            && WorkspaceReviewFileNavigationPolicy.navigationFiles(configuration.navigationFiles).count > 1
            && (hostedInPanel || fileListLeaf.opensBeside
                || (AdaptiveWidth.isWide(traitCollection) && navigationController != nil))
    }

    /// The file list pushes onto this screen's stack instead of opening
    /// beside it: hosted in a panel, or with no pane host to open beside.
    private var pushesFileList: Bool {
        hostedInPanel || !fileListLeaf.opensBeside
    }

    /// Whether the file list lays out as this screen's own leaf.
    private var usesReviewFileColumn: Bool {
        !pushesFileList && showsFileListEntry
    }

    private var showsReviewFileList: Bool {
        usesReviewFileColumn && showsFileListColumn && !isEditingCurrentFile
    }

    private func adjacentReviewFile(_ direction: FileBrowserNavigationDirection) -> WorkspaceReviewFile? {
        WorkspaceReviewFileNavigationPolicy.adjacentFile(
            in: configuration.navigationFiles,
            currentPath: currentFile.path,
            direction: direction
        )
    }

    /// Previous or next file as a reader bar item. Horizontal swipes stay
    /// reserved for Back.
    private func makeAdjacentItem(_ direction: FileBrowserNavigationDirection) -> UIBarButtonItem {
        let action: ReaderBarAction = direction == .previous ? .previousFile : .nextFile
        let item = UIBarButtonItem(
            title: action.label,
            image: UIImage(systemName: action.systemImage),
            primaryAction: UIAction { [weak self] _ in self?.navigateToAdjacentReviewFile(direction) }
        )
        item.accessibilityLabel = direction == .previous ? "Previous file" : "Next file"
        item.accessibilityIdentifier = direction == .previous ? "fileViewer.previous" : "fileViewer.next"
        return item
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        let root: UIView = view
        transitionView.clipsToBounds = true
        for (subview, parent) in [(transitionView, root), (pageView, transitionView)] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(subview)
            NSLayoutConstraint.activate([
                subview.topAnchor.constraint(equalTo: parent.topAnchor),
                subview.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
                subview.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
                subview.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            ])
        }
        progressPanel.isHidden = true
        progressPanel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progressPanel)
        NSLayoutConstraint.activate([
            progressPanel.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            progressPanel.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            progressPanel.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -32),
        ])
        addChild(fileListLeaf)
        view.addSubview(fileListLeaf.view)
        fileListLeaf.view.frame = .zero
        fileListLeaf.didMove(toParent: self)
        registerForTraitChanges([UITraitHorizontalSizeClass.self]) { (screen: Self, _) in
            screen.setNeedsUpdateProperties()
        }
        readerBar.presenter = self
        readerBar.onLayoutChange = { [weak self] in self?.setNeedsUpdateProperties() }
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        isOnScreen = true
        // Like the hosted screen's `.task(id:)`s: each appearance loads again.
        restartDiffLoad()
        quickActionTask?.cancel()
        quickActionTask = Task { [weak self] in await self?.loadQuickActionsIfNeeded() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isOnScreen = false
        diffTask?.cancel()
        diffTask = nil
        quickActionTask?.cancel()
        quickActionTask = nil
    }

    override func updateProperties() {
        super.updateProperties()
        let themeID = AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()
        let palette = themeID.palette
        view.backgroundColor = palette.ui.bgDark
        let wasLocked = lockCover != nil
        if ScopedLockCoverViewController.covers(self, hiding: transitionView, cover: &lockCover, target: lockTarget) {
            navigationItem.leftBarButtonItems = nil
            return
        }
        if wasLocked { restartDiffLoad() }
        // Observed: the connection's client arriving re-runs this pass.
        let client = connection.apiClient
        if client != nil, diffFailedWithoutClient, isOnScreen {
            diffFailedWithoutClient = false
            restartDiffLoad()
            quickActionTask?.cancel()
            quickActionTask = Task { [weak self] in await self?.loadQuickActionsIfNeeded() }
        }
        reconcileContent()
        updateMountedContent(themeID: themeID)
        stashButton.update(
            on: view,
            presenter: self,
            stash: diffReader.flatMap { _ in sharedReview } ?? configuration.reviewCommentSelectionScope?.router.stash,
            leadingAccessoryCount: 0,
            palette: palette
        )
        progressPanel.apply(palette)
        progressPanel.text = launchActionInFlightTitle
        progressPanel.isHidden = launchActionInFlightTitle == nil
        view.bringSubviewToFront(progressPanel)
        updateFileListColumn()
        updateBar()
    }

    // MARK: Content

    private var wantedKey: MountKey {
        let body: MountKey.Body
        if currentRenderer == .workspaceFile {
            body = .currentFile
        } else {
            switch WorkspaceReviewFileDetailPhase.resolve(diff: diff, error: error) {
            case .loading:
                body = .loading
            case .unavailable(let message):
                body = .unavailable(message)
            case .loaded(let loaded):
                if let nonText = loaded.nonText {
                    body = .nonText(NonTextDiffSides.resolve(nonText, beforeRevision: "HEAD", afterRevision: nil))
                } else if isNewFile, sharedReview == nil {
                    body = .currentFile
                } else if isDeletedFile {
                    body = .deletedDiff
                } else {
                    body = .tabs(shownTab)
                }
            }
        }
        return MountKey(path: currentFile.path, body: body)
    }

    private func reconcileContent() {
        let key = wantedKey
        guard key != mountedKey else { return }
        unmountContent()
        mountedKey = key
        let page = UIView()
        add(page, to: pageView)
        switch key.body {
        case .loading:
            ReviewPagePlaceholder.showLoading(String(localized: "Loading file review…"), on: page)
        case .unavailable(let message):
            add(ReviewPagePlaceholder.unavailable(title: String(localized: "Review Unavailable"), message: message), to: page)
        case .currentFile, .deletedDiff, .tabs, .nonText:
            mountReview(key.body, on: page)
        }
        if configuration.allowsHorizontalBackSwipe {
            let installer = HorizontalBackSwipeGestureInstaller { [weak self] in
                guard let self, !self.isEditingCurrentFile, self.parentOwnsBackSwipe else { return }
                self.navigateBack()
            }
            installer.install(on: page)
            backSwipe = installer
        }
#if DEBUG
        if FileMotionDebugMarker.isEnabled {
            let marker = FileMotionDebugMarker(path: currentFile.path)
            marker.translatesAutoresizingMaskIntoConstraints = false
            pageView.addSubview(marker)
            NSLayoutConstraint.activate([
                marker.topAnchor.constraint(equalTo: pageView.safeAreaLayoutGuide.topAnchor),
                marker.leadingAnchor.constraint(equalTo: pageView.leadingAnchor),
                marker.trailingAnchor.constraint(equalTo: pageView.trailingAnchor),
            ])
            motionMarker = marker
        }
#endif
    }

    /// Header, then the current bytes, the diff, or the tabs.
    private func mountReview(_ body: MountKey.Body, on page: UIView) {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(stack)
        let safe = page.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: safe.topAnchor),
            stack.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
        ])
        let summary = ReviewFileSummaryBarView()
        stack.addArrangedSubview(summary)
        self.summary = summary

        if case .tabs(let tab) = body {
            let tabs = UISegmentedControl(items: DetailTab.allCases.map(\.title))
            tabs.selectedSegmentIndex = tab.rawValue
            tabs.addAction(UIAction { [weak self, weak tabs] _ in
                guard let self, let tabs, let tab = DetailTab(rawValue: tabs.selectedSegmentIndex) else { return }
                self.selectedTab = tab
            }, for: .valueChanged)
            tabs.accessibilityLabel = String(localized: "View")
            stack.addArrangedSubview(ReviewSegmentedControlSlot.wrap(tabs))
            self.tabs = tabs
        }

        let divider = UIView()
        divider.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)).isActive = true
        stack.addArrangedSubview(divider)
        self.divider = divider

        let content: UIView
        switch body {
        case .currentFile, .tabs(.current):
            content = mountCurrentFile()
        case .nonText(let sides):
            content = mountNonTextPreview(sides)
        default:
            content = mountDiffReader()
        }
        stack.addArrangedSubview(content)
    }

    /// Where the file's own bytes are read: the checkout, or the session's folder where Git goes by session.
    private var contentSource: FileBrowserContentSource {
        connection.gitSession(configuration.selectedSessionId).map { .sessionFile(sessionId: $0) } ?? .workspaceFile
    }

    /// Current bytes of the file in this checkout, read through the workspace
    /// origin, so an eligible text file offers Edit. Deleted files never get
    /// here: they stay diff-only and are never recreated.
    /// The current-bytes reader under the header: this checkout's workspace
    /// file, in a pane whose Edit joins this screen's bar. The review keeps
    /// the one staged-comment button.
    var currentFileViewerConfiguration: FileViewerViewController.Configuration {
        FileViewerViewController.Configuration(
            workspaceId: configuration.workspaceId,
            worktreeId: configuration.worktreeId,
            serverId: configuration.serverId,
            filePath: currentFile.path,
            fileName: currentFile.path.lastPathComponentForDisplay,
            source: contentSource,
            sessionId: configuration.selectedSessionId,
            chromeMode: .treePane,
            allowsHorizontalBackSwipe: configuration.allowsHorizontalBackSwipe,
            showsReviewCommentStash: false,
            reviewCommentSelectionScope: configuration.reviewCommentSelectionScope
        )
    }

    private func mountCurrentFile() -> UIView {
        let viewer = FileViewerViewController(
            configuration: currentFileViewerConfiguration,
            services: .init(connection: connection)
        )
        viewer.onBackNavigation = { [weak self] in self?.navigateBack() }
        viewer.onEditingChange = { [weak self] editing in
            guard let self else { return }
            isEditingCurrentFile = editing
            if !editing { diffRevision += 1 }
        }
        let container = UIView()
        addChild(viewer)
        add(viewer.view, to: container)
        viewer.didMove(toParent: self)
        mountedChildren.append(viewer)
        currentFileViewer = viewer
        return container
    }

    /// The file itself for a diff with no text: each version that exists.
    private func mountNonTextPreview(_ sides: [NonTextDiffSides.Side]) -> UIView {
        let preview = NonTextDiffPreviewViewController(
            configuration: .init(
                workspaceId: configuration.workspaceId,
                path: currentFile.path,
                sides: sides,
                source: contentSource,
                worktreeId: configuration.worktreeId,
                serverId: configuration.serverId,
                sessionId: configuration.selectedSessionId,
                reviewCommentSelectionScope: configuration.reviewCommentSelectionScope
            ),
            services: .init(connection: connection)
        )
        preview.onViewerChange = { [weak self] in self?.setNeedsUpdateProperties() }
        nonTextPreview = preview
        let container = UIView()
        addChild(preview)
        add(preview.view, to: container)
        preview.didMove(toParent: self)
        mountedChildren.append(preview)
        return container
    }

    private func mountDiffReader() -> UIView {
        let reader = DiffReaderView()
        reader.viewingOptionsItemIsOnBar = { [weak self, weak reader] in
            guard let self, let reader else { return false }
            return readerBar.trailingItems.contains { $0 === reader.viewingOptionsItem }
        }
        diffReader = reader
        return reader
    }

    private func unmountContent() {
        for child in mountedChildren {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        mountedChildren = []
        for view in pageView.subviews {
            view.removeFromSuperview()
        }
        summary = nil
        tabs = nil
        divider = nil
        diffReader = nil
        currentFileViewer = nil
        nonTextPreview = nil
        backSwipe = nil
#if DEBUG
        motionMarker = nil
#endif
    }

    private func add(_ subview: UIView, to container: UIView) {
        subview.translatesAutoresizingMaskIntoConstraints = false
        container.insertSubview(subview, at: 0)
        NSLayoutConstraint.activate([
            subview.topAnchor.constraint(equalTo: container.topAnchor),
            subview.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            subview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            subview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
    }

    /// Updates what stays mounted: the header's counts, the tabs, the
    /// divider's theme color, the diff.
    private func updateMountedContent(themeID: ThemeID) {
        let palette = themeID.palette
        updateSummary(themeID: themeID)
        divider?.backgroundColor = palette.ui.comment.withAlphaComponent(0.2)
        tabs?.superview?.isHidden = isEditingCurrentFile
        if let tabs, tabs.selectedSegmentIndex != shownTab.rawValue {
            tabs.selectedSegmentIndex = shownTab.rawValue
        }
        if let diffReader, let diff {
            var selection = reviewCommentSelectionContext ?? configuration.reviewCommentSelectionScope?.makeContext()
            if let sharedReview, let chat = configuration.reviewCommentSelectionScope?.router {
                selection = ReviewCommentSelectionContext(
                    router: sharedReview.router(like: chat, on: self), sessionId: configuration.selectedSessionId, filePath: currentFile.path
                )
                sharedReview.show(on: currentFile.path, in: diffReader, like: chat, on: self)
            }
            diffReader.reviewCommentSelectionContext = selection
            diffReader.sourceContext = selection?.sourceContext(surface: .fullScreenDiff, filePath: currentFile.path)
            diffReader.installBackSwipe(action: horizontalBackSwipeAction)
            diffReader.setDiff(
                hunks: diff.hunks,
                filePath: currentFile.path,
                emptyDescription: "This file has no textual diff to show."
            )
        }
    }

    private func updateSummary(themeID: ThemeID) {
        guard let summary else { return }
        let file = currentFile
        summary.apply(
            ReviewFileSummaryBarView.Values(
                path: file.path,
                status: file.status,
                statusLabel: file.statusLabel,
                addedLines: currentRenderer == .workspaceFile ? file.addedLines : diff?.addedLines,
                removedLines: currentRenderer == .workspaceFile ? file.removedLines : diff?.removedLines
            ),
            themeID: themeID
        )
    }

    // MARK: File list column

    private struct FileListPanel: Identifiable {
        var id: Int { 0 }
    }

    private func updateFileListColumn() {
        guard showsReviewFileList, let root = AppRootEnvironment.near(self) else {
            fileListLeaf.show(nil, root: nil)
            return
        }
        let files = WorkspaceReviewFileNavigationPolicy.navigationFiles(configuration.navigationFiles)
        fileList?.update(files: files, currentPath: currentFile.path)
        fileListLeaf.onDismissRequested = { [weak self] in self?.showsFileListColumn = false }
        fileListLeaf.show(
            AttachedLeafController.Panel(
                id: AnyHashable(FileListPanel().id),
                pairing: PanePairing(.listBesideReader, beside: .review),
                makeScreen: { [weak self] in
                    let list = ReviewFileListViewController(
                        files: files,
                        currentPath: self?.currentFile.path,
                        onSelect: { file in self?.selectReviewFile(file) },
                        onHide: { self?.showsFileListColumn = false }
                    )
                    self?.fileList = list
                    return list
                }
            ),
            root: root
        )
    }

    // MARK: Bar

    private func updateBar() {
        navigationItem.title = currentFile.path.lastPathComponentForDisplay
        var leading: [UIBarButtonItem] = []
        if onClose != nil { leading.append(closeItem) }
        let viewerBar = barViewer?.bar
        if viewerBar?.isEditing == true, let viewerBar {
            // The editor owns the bar while typing: status, Preview, Done.
            setItems(leading: leading, trailing: viewerBar.trailingItems)
            navigationItem.additionalOverflowItems = nil
            return
        }
        if pushesFileList ? showsFileListEntry : (usesReviewFileColumn && !showsFileListColumn) {
            leading.append(showFilesItem)
        }
        // Read so this bar follows the viewer's as its offers arrive (`FileViewerBar` is observed).
        _ = viewerBar?.trailingItems
        updateReaderBarOffers()
        setItems(leading: leading, trailing: readerBar.trailingItems)
        if navigationItem.additionalOverflowItems !== actionMenu {
            navigationItem.additionalOverflowItems = actionMenu
        }
    }

    /// What the bar offers now: the embedded viewer's actions (the File tab's
    /// Edit, Find, Outline, Copy, source toggle, Viewing Options, and Share;
    /// a file with no text diff's Share), else this screen's Share of the
    /// shown tab, then the diff's Viewing Options and the previous and next
    /// file.
    private func updateReaderBarOffers() {
        let viewer = barViewer?.bar.reader
        var offers = viewer?.offers ?? [:]
        if offers[.share] == nil, let share = shareBarItem() { offers[.share] = [share] }
        if let diffReader, diffReader.offersViewingOptions {
            offers[.viewingOptions] = [diffReader.viewingOptionsItem]
        }
        if adjacentReviewFile(.previous) != nil { offers[.previousFile] = [previousFileItem] }
        if adjacentReviewFile(.next) != nil { offers[.nextFile] = [nextFileItem] }
        readerBar.update(offers: offers, documentActions: viewer?.documentActions ?? [])
    }

    /// New Session and the prompt templates in the system overflow (vertical
    /// rail aware), built each time it opens; disabled while a launch runs.
    private lazy var actionMenu = UIDeferredMenuElement.uncached { [weak self] completion in
        completion(self?.actionMenuElements() ?? [])
    }

    private func setItems(leading: [UIBarButtonItem], trailing: [UIBarButtonItem]) {
        if !(navigationItem.leftBarButtonItems ?? []).elementsEqual(leading, by: ===) {
            navigationItem.leftBarButtonItems = leading
        }
        if !(navigationItem.rightBarButtonItems ?? []).elementsEqual(trailing, by: ===) {
            navigationItem.rightBarButtonItems = trailing
        }
    }

    private func shareBarItem() -> UIBarButtonItem? {
        guard let diff, let content = toolbarShareableContent else {
            shareItem = nil
            shareItemKey = nil
            return nil
        }
        let key = ShareKey(path: currentFile.path, tab: shownTab, diff: diff)
        if let shareItem, shareItemKey == key { return shareItem }
        let item = FileSharePresenter.makeShareBarButtonItem(for: content, from: self)
        shareItem = item
        shareItemKey = key
        return item
    }

    private var toolbarShareableContent: FileShareService.ShareableContent? {
        guard currentRenderer == .review, let diff else { return nil }
        return shareableContentForReview(diff: diff)
    }

    /// Diff tab: the rendered diff with colored backgrounds and gutter bars.
    /// Current tab (or new/deleted files): the full file content.
    private func shareableContentForReview(
        diff: WorkspaceReviewDiffResponse
    ) -> FileShareService.ShareableContent? {
        let showingDiff = diffReader != nil && shownTab == .diff && !isDeletedFile
            || isDeletedFile  // deleted files always show diff

        if showingDiff, !diff.hunks.isEmpty {
            return .diff(diff.hunks, filePath: currentFile.path)
        }

        guard !diff.currentText.isEmpty else { return nil }
        let content = FileShareService.ShareableContent.fromText(diff.currentText, filePath: currentFile.path)
        if case .html(let html, let fileName, nil) = content {
            let pageContext = currentFileViewerConfiguration.fileAccess.makeHTMLPageContext(
                sourcePath: currentFile.path,
                api: apiClient
            )
            return .html(html, fileName: fileName, pageContext: pageContext)
        }
        return content
    }

    /// The bar's … entries (turned-off reader actions, the viewer's document
    /// actions, and Edit, which customizes it), then New Session and the prompt
    /// templates: one system overflow, never a second.
    private func actionMenuElements() -> [UIMenuElement] {
        let busy = launchActionInFlightTitle != nil
        // The viewer's offers are not observed, so read them fresh as the menu opens.
        updateReaderBarOffers()
        // The reader's … may hold nothing here: a bar that draws Edit itself
        // (`ReaderBar.drawsCustomizeItem`) has no row to offer, and an empty
        // inline group would draw a divider with nothing above it.
        let readerRows = readerBar.overflowElements()
        let reader: [UIMenuElement] = readerRows.isEmpty ? [] : [UIMenu(options: .displayInline, children: readerRows)]
        return reader + WorkspaceQuickActionMenu.elements(
            offersTemplates: connection.offersPromptTemplates,
            options: quickActionOptions,
            isLoading: isLoadingQuickActions,
            newSessionDisabled: busy,
            templatesDisabled: busy,
            onNewSession: { [weak self] in await self?.startEmptySession() },
            onTemplate: { [weak self] option in await self?.createQuickActionSession(option: option) }
        )
    }

    // MARK: Sessions

    private var quickActionLauncher: WorkspaceQuickActionLauncher {
        WorkspaceQuickActionLauncher(
            connection: connection,
            apiClient: apiClient,
            navigation: appNavigation,
            workspaceId: configuration.workspaceId,
            worktreeId: configuration.worktreeId,
            selectedSessionId: configuration.selectedSessionId,
            presenter: self,
            isLaunching: { [weak self] in self?.launchActionInFlightTitle != nil },
            setProgress: { [weak self] in self?.launchActionInFlightTitle = $0 },
            push: pushChat
        )
    }

    private func startEmptySession() async {
        let filePath = currentFile.path
        await quickActionLauncher.startEmptySession { session in
            .attaching(sessionId: session.id, filePath: filePath)
        }
    }

    private func createQuickActionSession(option: WorkspaceQuickActionOption) async {
        await quickActionLauncher.createSession(option: option, paths: [currentFile.path])
    }

    private func loadQuickActionsIfNeeded() async {
        guard connection.offersPromptTemplates, !isLoadingQuickActions, let api = apiClient else { return }

        isLoadingQuickActions = true
        defer { isLoadingQuickActions = false }

        do {
            quickActionOptions = try await api.getWorkspaceQuickActions(
                workspaceId: configuration.workspaceId,
                selectedSessionId: configuration.selectedSessionId,
                worktreeId: configuration.worktreeId
            ).actions
        } catch {
            quickActionOptions = []
        }
    }

    // MARK: Diff

    private func restartDiffLoad() {
        guard isOnScreen, lockTarget.map(ScopedLockService.shared.isLocked) != true else { return }
        diffTask?.cancel()
        let file = currentFile
        diffTask = Task { [weak self] in await self?.loadDiff(for: file) }
    }

    private func isCurrentReviewFile(_ requestedFile: WorkspaceReviewFile) -> Bool {
        !Task.isCancelled && currentFile.path == requestedFile.path
    }

    /// File changes clear `diff` before this runs. A reload of the same file
    /// after an edit keeps the shown diff (and the mounted File tab) until the
    /// new one arrives.
    private func loadDiff(for requestedFile: WorkspaceReviewFile) async {
        guard WorkspaceReviewFileRenderingPolicy.renderer(
            for: requestedFile.path,
            status: requestedFile.status
        ) == .review else { return }
        guard let api = apiClient else {
            diffFailedWithoutClient = true
            error = "Server is offline."
            return
        }
        diffFailedWithoutClient = false
        await waitForSaveInFlight(path: requestedFile.path)
        guard isCurrentReviewFile(requestedFile) else { return }

        do {
            let loadedDiff = try await loadBestAvailableDiff(api: api, file: requestedFile)
            guard isCurrentReviewFile(requestedFile) else { return }
            diff = loadedDiff
            error = nil
        } catch {
            guard isCurrentReviewFile(requestedFile) else { return }
            self.error = error.localizedDescription
        }
    }

    /// Done starts the save without waiting; the diff must show the saved bytes.
    private func waitForSaveInFlight(path: String) async {
        guard let serverId = configuration.serverId, !serverId.isEmpty else { return }
        let identity = WorkspaceFileEditIdentity(
            serverId: serverId,
            workspaceId: configuration.workspaceId,
            worktreeId: configuration.worktreeId,
            path: path
        )
        await WorkspaceFileEditSessionRegistry.shared.session(for: identity)?.waitForInFlightWrite()
    }

    private func loadBestAvailableDiff(api: APIClient, file: WorkspaceReviewFile) async throws -> WorkspaceReviewDiffResponse {
        // Shared comments stand on Git's diff, as on the server's page, not on the session's own edits.
        if sharedReview == nil, let selectedSessionId = configuration.selectedSessionId {
            do {
                let sessionDiff = try await api.getSessionDiff(
                    workspaceId: configuration.workspaceId,
                    sessionId: selectedSessionId,
                    path: file.path
                )
                if !Self.shouldFallbackToWorkspaceDiff(sessionDiff: sessionDiff, file: file) {
                    return sessionDiff
                }
            } catch {
                // Older sessions may lack trace mutations for this path; fall back to the
                // Git work-tree diff so the review surface still opens.
            }
        }

        return try await api.getWorkspaceReviewDiff(
            workspaceId: configuration.workspaceId,
            path: file.path,
            selectedSessionId: configuration.selectedSessionId,
            worktreeId: configuration.worktreeId
        )
    }

    nonisolated static func shouldFallbackToWorkspaceDiff(
        sessionDiff: WorkspaceReviewDiffResponse,
        file: WorkspaceReviewFile
    ) -> Bool {
        let visibleGitLineChanges = (file.addedLines ?? 0) + (file.removedLines ?? 0)
        guard visibleGitLineChanges > 0 else { return false }
        return sessionDiff.hunks.isEmpty
            && sessionDiff.addedLines == 0
            && sessionDiff.removedLines == 0
    }

    // MARK: Navigation

    private func navigateToAdjacentReviewFile(_ direction: FileBrowserNavigationDirection) {
        guard let nextFile = adjacentReviewFile(direction) else { return }
        show(nextFile, direction: direction)
    }

    private func selectReviewFile(_ file: WorkspaceReviewFile) {
        guard file.path != currentFile.path else { return }
        let files = WorkspaceReviewFileNavigationPolicy.navigationFiles(configuration.navigationFiles)
        let currentIndex = files.firstIndex(where: { $0.path == currentFile.path }) ?? 0
        let nextIndex = files.firstIndex(where: { $0.path == file.path }) ?? currentIndex
        show(file, direction: nextIndex >= currentIndex ? .next : .previous)
    }

    /// Shows `file`, sliding the page in from `direction`'s edge.
    private func show(_ file: WorkspaceReviewFile, direction: FileBrowserNavigationDirection) {
        let spec = FileBrowserPushTransitionPolicy.directionalSpec(
            for: direction,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
        let outgoing = spec == nil ? nil : pageView.snapshotView(afterScreenUpdates: false)
        activeFile = file
        diff = nil
        error = nil
        diffFailedWithoutClient = false
        restartDiffLoad()
        updatePropertiesIfNeeded()
        guard let spec, let outgoing else { return }
        outgoing.frame = pageView.frame
        transitionView.addSubview(outgoing)
        let width = transitionView.bounds.width
        let flip: CGFloat = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        func offset(_ edge: FileBrowserPushTransitionEdge) -> CGAffineTransform {
            CGAffineTransform(translationX: (edge == .trailing ? width : -width) * flip, y: 0)
        }
        pageView.transform = offset(spec.insertion)
        pageView.alpha = 0
        UIView.animate(
            withDuration: FileBrowserPushTransitionPolicy.duration,
            delay: 0,
            options: [.curveEaseInOut, .allowUserInteraction]
        ) { [pageView] in
            pageView.transform = .identity
            pageView.alpha = 1
            outgoing.transform = offset(spec.removal)
            outgoing.alpha = 0
        } completion: { _ in
            outgoing.removeFromSuperview()
        }
    }

    /// Pops the review, or closes the modal it is the root of.
    private func navigateBack() {
        Router.finish(self)
    }
}

/// The review's files: this screen's own attached leaf, or, hosted in a
/// panel (`hostedInPanel`), pushed in the panel's navigation with its native
/// back button instead of Hide Files. The current file is checked.
@MainActor
final class ReviewFileListViewController: UICollectionViewController {
    private var files: [WorkspaceReviewFile]
    private var currentPath: String?
    private let onSelect: (WorkspaceReviewFile) -> Void
    private let onHide: () -> Void
    private let lockTarget: ScopedLockTarget?
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>?
    private var themeID: ThemeID?

    init(
        files: [WorkspaceReviewFile],
        currentPath: String?,
        hostedInPanel: Bool = false,
        lockTarget: ScopedLockTarget? = nil,
        onSelect: @escaping (WorkspaceReviewFile) -> Void,
        onHide: @escaping () -> Void
    ) {
        self.files = files
        self.currentPath = currentPath
        self.lockTarget = lockTarget
        self.onSelect = onSelect
        self.onHide = onHide
        // Clear, so the theme's background set in `updateProperties` shows
        // behind the cards instead of the system grouped black.
        var layout = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        layout.backgroundColor = .clear
        super.init(collectionViewLayout: UICollectionViewCompositionalLayout.list(using: layout))
        title = String(localized: "Files")
        if !hostedInPanel {
            let hide = UIBarButtonItem(
                title: String(localized: "Hide Files"),
                image: UIImage(systemName: "sidebar.trailing"),
                primaryAction: UIAction { [weak self] _ in self?.onHide() }
            )
            hide.accessibilityIdentifier = "review-file.list.hide"
            navigationItem.leftBarButtonItem = hide
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func update(files: [WorkspaceReviewFile], currentPath: String) {
        guard files != self.files || currentPath != self.currentPath else { return }
        let reconfigure = Set([self.currentPath, currentPath].compactMap { $0 })
        self.files = files
        self.currentPath = currentPath
        applySnapshot(reconfiguring: reconfigure)
    }

    override func updateProperties() {
        super.updateProperties()
        // Pushed over a review, a lock takes the list away: the review shows the cover.
        if let lockTarget, ScopedLockService.shared.isLocked(lockTarget), !view.isHidden {
            view.isHidden = true
            Task { Router.finish(self) }
        }
        // Observation tracking re-runs this when the theme store changes.
        let current = AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()
        guard current != themeID else { return }
        themeID = current
        overrideUserInterfaceStyle = current.preferredColorScheme == .light ? .light : .dark
        view.backgroundColor = current.palette.ui.bg
        collectionView.backgroundColor = current.palette.ui.bg
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.accessibilityIdentifier = "review-file.list"
        let registration = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, path in
            var content = UIListContentConfiguration.cell()
            content.text = path.lastPathComponentForDisplay
            content.textProperties.numberOfLines = 1
            content.textProperties.lineBreakMode = .byTruncatingMiddle
            cell.contentConfiguration = content
            let isCurrent = path == self?.currentPath
            cell.accessories = isCurrent ? [.checkmark()] : []
            cell.accessibilityIdentifier = "review-file.list.row"
            cell.accessibilityTraits = isCurrent ? [.button, .selected] : .button
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, path in
            collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: path)
        }
        applySnapshot(reconfiguring: [])
    }

    private func applySnapshot(reconfiguring paths: Set<String>) {
        guard let dataSource else { return }
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(files.map(\.path))
        snapshot.reconfigureItems(snapshot.itemIdentifiers.filter(paths.contains))
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let path = dataSource?.itemIdentifier(for: indexPath),
              let file = files.first(where: { $0.path == path }) else { return }
        onSelect(file)
    }
}

/// New Session and the prompt templates that start a session about a file
/// or commit, as review screens list them in their overflow menu.
@MainActor
enum WorkspaceQuickActionMenu {
    /// Project templates first, then by command name.
    static func sorted(_ options: [WorkspaceQuickActionOption]) -> [WorkspaceQuickActionOption] {
        options.sorted { left, right in
            if left.sourceScope != right.sourceScope {
                if left.sourceScope == "project" { return true }
                if right.sourceScope == "project" { return false }
            }
            return left.commandName.localizedCaseInsensitiveCompare(right.commandName) == .orderedAscending
        }
    }

    /// `offersTemplates`: whether the server lists any (`ServerConnection.offersPromptTemplates`).
    static func elements(
        offersTemplates: Bool,
        options: [WorkspaceQuickActionOption],
        isLoading: Bool,
        newSessionDisabled: Bool,
        templatesDisabled: Bool,
        onNewSession: @escaping @MainActor () async -> Void,
        onTemplate: @escaping @MainActor (WorkspaceQuickActionOption) async -> Void
    ) -> [UIMenuElement] {
        let newSession = UIAction(
            title: String(localized: "New Session"),
            image: UIImage(systemName: "square.and.pencil"),
            attributes: newSessionDisabled ? .disabled : []
        ) { _ in
            Task { await onNewSession() }
        }
        guard offersTemplates else { return [newSession] }
        let sortedOptions = sorted(options)
        let templates: [UIMenuElement]
        if isLoading && options.isEmpty {
            templates = [UIAction(title: String(localized: "Loading templates…"), attributes: .disabled) { _ in }]
        } else if sortedOptions.isEmpty {
            templates = [UIAction(title: String(localized: "No prompt templates"), attributes: .disabled) { _ in }]
        } else {
            templates = sortedOptions.map { option in
                UIAction(
                    title: "/\(option.commandName)",
                    image: UIImage(systemName: SlashCommand.Source.prompt.iconName),
                    attributes: templatesDisabled ? .disabled : []
                ) { _ in
                    Task { await onTemplate(option) }
                }
            }
        }
        return [
            newSession,
            UIMenu(title: String(localized: "Prompt Templates"), options: .displayInline, children: templates),
        ]
    }

    static func presentLaunchError(_ message: String, from presenter: UIViewController?) {
        presenter?.errorAlerts.show(title: String(localized: "Unable to start action"), message: message)
    }
}

/// A review page while it loads, or when it cannot show its content.
@MainActor
enum ReviewPagePlaceholder {
    /// A spinner over `text`, centered in `page`.
    static func showLoading(_ text: String, on page: UIView) {
        let loading = UIContentUnavailableView(configuration: .loadState(
            .loading(text),
            palette: ThemeRuntimeState.currentPalette()
        ))
        loading.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(loading)
        NSLayoutConstraint.activate([
            loading.topAnchor.constraint(equalTo: page.topAnchor),
            loading.bottomAnchor.constraint(equalTo: page.bottomAnchor),
            loading.leadingAnchor.constraint(equalTo: page.leadingAnchor),
            loading.trailingAnchor.constraint(equalTo: page.trailingAnchor),
        ])
    }

    static func unavailable(title: String, message: String) -> UIView {
        show(.failed(title: title, message: message, retry: nil))
    }

    static func show(_ state: LoadState) -> UIView {
        UIContentUnavailableView(loadState: state)
    }
}

extension WorkspaceReviewFileDetailViewController: LockedPage {
    var pageLock: ScopedLockTarget? { lockTarget }
}
