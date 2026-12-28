import UIKit

/// The guided composer: the launch error, the staged
/// review-comment pill, and the chat's composer (`ChatComposerOwner`), with the
/// workspace (Agents and Schedules only), model, and thinking pills in its
/// action row. At accessibility
/// text sizes those pills do not fit the row and sit in a panel below it.
/// The compact presentation (`GuidedControlComposerPresentation`) shows none
/// of them until the field is in use: a page for one thing carries just the
/// field, the mic, and Send at rest.
///
/// A screen embeds it as a child pinned above the keyboard (Agents, Schedules,
/// Custom Themes, the guided session sheet, and the detail pages in the compact
/// presentation). Its state and launch live in
/// `GuidedControlComposerModel`; this controller draws them, presents the model
/// picker and the comment stash, and is the composer's `ChatComposerSource`
/// (`+Source`).
@MainActor
final class GuidedControlComposerController: UIViewController {
    let model: GuidedControlComposerModel
    let root: AppRootEnvironment

    let composer = ChatComposerOwner()
    private let stack = UIStackView()
    private let errorLabel = UILabel()
    private let errorRow = UIView()
    private let screenErrorLabel = UILabel()
    private let screenErrorRow = UIView()
    private var screenError: String?
    private var isHeldOff = false
    /// The staged-comment pill and, while open, its drawer.
    /// The pill row draws at the pill's height; its touch band reaches into the stack's top margin
    /// and the spacing below.
    private let reviewStrip: UIStackView = ExtensionStripPillHitBandStackView()
    private let reviewPill = ReviewCommentStripPillView()
    private let reviewDrawer = ReviewCommentStashDrawerView()
    private let stackedPanel = UIStackView()
    /// The compact bar's panel sits on the bar's own glass: its pills would
    /// otherwise lie on the page's text.
    private let stackedBackdrop = ComposerThemedPanelView()
    private let stackedWorkspaceRow = UIStackView()
    private let stackedWorkspacePill = ComposerToolbarPillButton()
    private let stackedModelPill = ComposerToolbarPillButton()
    private let stackedThinkingPill = ComposerToolbarPillButton()
    private let projectIcons = ProjectIcons()
    private var iconLoadObserver: NSObjectProtocol?

    /// The accessibility-size panel's thinking popover while it is up.
    private weak var stackedThinkingPicker: UIViewController?
    private let modelPicker = RouterModalPresenter()
    private let commentStash = RouterModalPresenter()

    init(
        configuration: GuidedControlComposerConfiguration,
        root: AppRootEnvironment,
        connection: (@MainActor () -> ServerConnection)? = nil,
        onSessionPrepared: ((WorkspaceSessionNavTarget) -> Void)? = nil
    ) {
        self.root = root
        model = GuidedControlComposerModel(
            configuration: configuration,
            connection: connection ?? { root.windowConnectionOrStandIn },
            navigation: root.navigation
        )
        model.drafts = root.composerDraftStore
        model.onSessionPrepared = onSessionPrepared
        super.init(nibName: nil, bundle: nil)
        // The AI sharing ask presents over the composer's screen, whatever window is frontmost.
        model.presenter = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var colors: ComposerThemeColors {
        ComposerThemeColors(palette: root.themeStore.activeThemeID.palette)
    }

    var thinkingTint: UIColor {
        root.themeStore.appTheme.thinking.color(for: model.thinkingLevel)
    }

    var stacksActionControls: Bool {
        traitCollection.preferredContentSizeCategory.isAccessibilityCategory
    }

    // MARK: - Embedding

    /// Adds the composer to `screen` as a child across its safe width, its
    /// bottom on the keyboard (the bottom safe area while there is none).
    func install(in screen: UIViewController) {
        screen.addChild(self)
        view.translatesAutoresizingMaskIntoConstraints = false
        screen.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: screen.view.safeAreaLayoutGuide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: screen.view.safeAreaLayoutGuide.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: screen.view.keyboardLayoutGuide.topAnchor),
        ])
        didMove(toParent: screen)
    }

    /// Content scrolls under the composer, as under a SwiftUI bottom safe-area
    /// inset: give `scrollView` room to scroll its end above it. Call from the
    /// screen's `viewDidLayoutSubviews()`.
    func insetContent(of scrollView: UIScrollView) {
        guard let container = view.superview else { return }
        let composerTop = view.convert(view.bounds, to: container).minY
        let covered = view.isHidden
            ? 0
            : max(0, container.bounds.maxY - container.safeAreaInsets.bottom - composerTop)
        guard abs(scrollView.contentInset.bottom - covered) > 0.5 else { return }
        scrollView.contentInset.bottom = covered
        scrollView.verticalScrollIndicatorInsets.bottom = covered
    }

    /// Holds the bar off its screen (a locked workspace, a page with nothing
    /// to revise). Everything the bar owns goes with it: the keyboard, a
    /// dictation take, and the model and thinking pickers.
    func setHidden(_ hidden: Bool) {
        isHeldOff = hidden
        applyHidden()
    }

    /// Also off a server whose sessions can't do what the bar is for (`EditWithSession.offers`).
    private func applyHidden() {
        let hidden = isHeldOff || !model.isOffered
        guard isViewLoaded, view.isHidden != hidden else { return }
        if hidden { dismissEverything() }
        view.isHidden = hidden
        view.superview?.setNeedsLayout()
    }

    private func dismissEverything() {
        view.endEditing(true)
        model.cancelVoiceTake()
        model.showModelPicker = false
        model.reviewCommentStashPresentation = nil
        for picker in [composer.bar.presentedPicker, stackedThinkingPicker] {
            picker?.dismiss(animated: false)
        }
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 8
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 0, bottom: 0, trailing: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        buildErrorRow(screenErrorRow, label: screenErrorLabel)
        buildErrorRow(errorRow, label: errorLabel)
        errorLabel.accessibilityIdentifier = "\(model.identifierPrefix).error"
        // Only a revision of reviewed text stages comments.
        if let comments = model.configuration.stagedComments {
            buildReviewStrip(comments: comments)
        }

        composer.source = self
        addChild(composer)
        stack.addArrangedSubview(composer.view)
        composer.didMove(toParent: self)

        buildStackedPanel()

        modelPicker.anchor = self
        commentStash.anchor = self
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: Self, _: UITraitCollection) in
            controller.setNeedsUpdateProperties()
            controller.composer.setNeedsUpdateProperties()
        }
        // The workspace button and its menu draw the workspace's artwork: a
        // Genmoji that lands after the first pass redraws them.
        iconLoadObserver = NotificationCenter.default.addObserver(
            forName: .oppiEntityIconDidLoad,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.setNeedsUpdateProperties() }
        }
    }

    isolated deinit {
        if let iconLoadObserver {
            NotificationCenter.default.removeObserver(iconLoadObserver)
        }
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        model.appear()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        for presenter in [modelPicker, commentStash] { presenter.sync() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model.disappear()
    }

    // MARK: - Updates

    override func updateProperties() {
        super.updateProperties()
        projectIcons.follow([model.connection])
        applyHidden()
        let colors = colors
        if let error = model.error {
            errorLabel.attributedText = Self.errorText(error, colors: colors)
            errorRow.isHidden = false
        } else {
            errorRow.isHidden = true
        }
        if let screenError {
            screenErrorLabel.attributedText = Self.errorText(screenError, colors: colors)
            screenErrorRow.isHidden = false
        } else {
            screenErrorRow.isHidden = true
        }
        model.reconcileReviewCommentDrawer()
        updateReviewStrip()
        // Setup runs from `viewIsAppearing`; the field still takes what is typed while it
        // does, so the sheet's first taps land and a request typed there is kept.
        composer.view.isUserInteractionEnabled = model.takesInput
        updateStackedPanel(colors: colors)
        updatePresenters()
    }

    private func updatePresenters() {
        let model = model
        modelPicker.update(
            id: model.showModelPicker ? "model-picker" : nil,
            presentation: .popoverOrSheet(detents: [.large()]).inNavigation(),
            source: model.modelPickerSource,
            root: root,
            clear: { [weak model] in model?.showModelPicker = false },
            screen: {
                let current = model.effectiveModelId
                let connection = model.connection
                return .liveController({ [weak model] in
                    ModelPickerViewController(
                        currentModel: current,
                        chatState: connection.chatState,
                        apiClient: { connection.apiClient },
                        hostDisplayName: connection.shownServerName,
                        onSelect: { model?.selectModel($0) },
                        canEditModelList: connection.keepsModelList
                    )
                }, update: { $0.currentModel = current })
            }
        )
        let stash = model.reviewCommentStashPresentation
        commentStash.update(
            id: stash.map { AnyHashable($0.id) },
            presentation: .sheet.inNavigation(),
            root: root,
            clear: { [weak model] in model?.reviewCommentStashPresentation = nil },
            screen: {
                .controller({ [weak model] in
                    guard let model, let comments = model.configuration.stagedComments else {
                        preconditionFailure("The stash sheet opens only with staged comments")
                    }
                    return ReviewCommentStashViewController(
                        stash: comments,
                        editing: stash?.initialEditingComment,
                        onClose: { [weak model] in model?.reviewCommentStashPresentation = nil }
                    )
                })
            }
        )
    }

    // MARK: - Staged comments

    private func buildReviewStrip(comments: ChatReviewCommentsController) {
        reviewStrip.axis = .vertical
        reviewStrip.alignment = .fill
        reviewStrip.spacing = 8
        reviewStrip.isLayoutMarginsRelativeArrangement = true
        reviewStrip.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        let pillRow: UIStackView = ExtensionStripPillHitBandStackView(arrangedSubviews: [reviewPill, UIView()])
        pillRow.axis = .horizontal
        pillRow.alignment = .center
        reviewStrip.addArrangedSubview(pillRow)
        reviewStrip.addArrangedSubview(reviewDrawer)
        reviewPill.onToggle = { [weak model] in model?.toggleReviewCommentDrawer() }
        reviewPill.onOpenFullScreen = { [weak model] in model?.presentReviewCommentStash() }
        reviewDrawer.onEdit = { [weak model] in model?.presentReviewCommentStash(editing: $0) }
        reviewDrawer.onDelete = { [weak comments] in comments?.delete($0) }
        stack.addArrangedSubview(reviewStrip)
    }

    private func updateReviewStrip() {
        guard let comments = model.configuration.stagedComments else { return }
        let presentation = model.reviewCommentPresentation
        reviewStrip.isHidden = !presentation.showsPill
        guard presentation.showsPill else { return }
        let themeID = root.themeStore.activeThemeID
        reviewPill.apply(
            count: presentation.pendingCount,
            isExpanded: model.reviewCommentDrawerExpanded,
            palette: themeID.palette
        )
        reviewDrawer.isHidden = !model.reviewCommentDrawerExpanded
        if model.reviewCommentDrawerExpanded {
            reviewDrawer.apply(comments: comments.stagedComments, themeID: themeID)
        }
    }

    /// The stacked thinking pill's popover, as the action row's pill shows
    /// its own. The picker closes itself on a choice.
    private func presentStackedThinkingPicker() {
        let picker = ComposerThinkingPickerController.make(
            levels: model.supportedThinkingLevels,
            selected: model.thinkingLevel,
            colors: colors,
            onSelect: { [weak model] in model?.selectThinkingLevel($0) },
            onSaveDefault: nil
        )
        stackedThinkingPicker = picker
        Router.present(
            picker,
            presentation: .popover.arrowDirections(.down).keepsPopoverInCompactWidth(),
            from: self,
            sourceView: stackedThinkingPill
        )
    }

    // MARK: - Building

    private func buildErrorRow(_ row: UIView, label: UILabel) {
        label.numberOfLines = 0
        label.adjustsFontForContentSizeCategory = true
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: row.topAnchor),
            label.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            label.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -16),
        ])
        row.isHidden = true
        stack.addArrangedSubview(row)
    }

    /// The screen's own error above the composer (Custom Themes and
    /// Schedules show a failed list load there).
    func setScreenError(_ message: String?, identifier: String) {
        screenErrorLabel.accessibilityIdentifier = identifier
        guard screenError != message else { return }
        screenError = message
        setNeedsUpdateProperties()
    }

    /// A warning symbol and the message in the theme's red caption.
    static func errorText(_ message: String, colors: ComposerThemeColors) -> NSAttributedString {
        let font = UIFont.preferredFont(forTextStyle: .caption1)
        let text = NSMutableAttributedString()
        if let symbol = UIImage(
            systemName: "exclamationmark.triangle.fill",
            withConfiguration: UIImage.SymbolConfiguration(font: font)
        )?.withTintColor(colors.red, renderingMode: .alwaysOriginal) {
            text.append(NSAttributedString(attachment: NSTextAttachment(image: symbol)))
            text.append(NSAttributedString(string: " "))
        }
        text.append(NSAttributedString(string: message))
        text.addAttributes([.font: font, .foregroundColor: colors.red], range: NSRange(location: 0, length: text.length))
        return text
    }

    private func buildStackedPanel() {
        stackedWorkspacePill.accessibilityIdentifier = "\(model.identifierPrefix).workspacePicker"
        stackedWorkspacePill.showsMenuAsPrimaryAction = true
        stackedModelPill.accessibilityIdentifier = "session.toolbar.model"
        stackedModelPill.accessibilityLabel = "Model"
        stackedModelPill.addAction(UIAction { [weak self, weak stackedModelPill] _ in
            guard let stackedModelPill else { return }
            self?.model.openModelPicker(from: stackedModelPill)
        }, for: .primaryActionTriggered)
        stackedThinkingPill.accessibilityIdentifier = "session.toolbar.thinking"
        stackedThinkingPill.accessibilityLabel = "Thinking level"
        stackedThinkingPill.addAction(UIAction { [weak self] _ in self?.presentStackedThinkingPicker() }, for: .primaryActionTriggered)

        stackedWorkspaceRow.addArrangedSubview(stackedWorkspacePill)
        stackedWorkspaceRow.addArrangedSubview(UIView())
        stackedWorkspaceRow.axis = .horizontal
        let toolbar = UIStackView(arrangedSubviews: [stackedModelPill, stackedThinkingPill, UIView()])
        toolbar.axis = .horizontal
        toolbar.alignment = .center
        toolbar.spacing = 6
        stackedPanel.addArrangedSubview(stackedWorkspaceRow)
        stackedPanel.addArrangedSubview(toolbar)
        stackedPanel.axis = .vertical
        stackedPanel.alignment = .fill
        stackedPanel.spacing = 6
        stackedPanel.isLayoutMarginsRelativeArrangement = true
        let compact = model.configuration.presentation == .compact
        stackedPanel.directionalLayoutMargins = compact
            ? NSDirectionalEdgeInsets(top: 12, leading: 28, bottom: 20, trailing: 28)
            : NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16)
        if compact {
            stackedBackdrop.translatesAutoresizingMaskIntoConstraints = false
            stackedBackdrop.isUserInteractionEnabled = false
            stackedPanel.insertSubview(stackedBackdrop, at: 0)
            NSLayoutConstraint.activate([
                stackedBackdrop.topAnchor.constraint(equalTo: stackedPanel.topAnchor),
                stackedBackdrop.bottomAnchor.constraint(equalTo: stackedPanel.bottomAnchor, constant: -8),
                stackedBackdrop.leadingAnchor.constraint(equalTo: stackedPanel.leadingAnchor, constant: 16),
                stackedBackdrop.trailingAnchor.constraint(equalTo: stackedPanel.trailingAnchor, constant: -16),
            ])
        }
        stackedPanel.isHidden = true
        for pill in [stackedWorkspacePill, stackedModelPill, stackedThinkingPill] {
            pill.heightAnchor.constraint(greaterThanOrEqualToConstant: ComposerInputMetrics.controlDiameter).isActive = true
        }
        stack.addArrangedSubview(stackedPanel)
    }

    private func updateStackedPanel(colors: ComposerThemeColors) {
        let showsPanel = stacksActionControls && model.isExpanded
        setStackedPanelHidden(!showsPanel)
        guard showsPanel else { return }
        stackedBackdrop.apply(colors: colors)
        let workspace = model.selectedWorkspace
        stackedWorkspaceRow.isHidden = !model.showsWorkspacePicker
        stackedWorkspacePill.apply(
            title: workspace?.name ?? "Workspace",
            icon: workspaceIcon(),
            tint: colors.fg,
            showsChevron: true,
            colors: colors
        )
        stackedWorkspacePill.menu = workspaceMenu()
        stackedWorkspacePill.accessibilityLabel = workspace.map { "Workspace picker, current workspace \($0.name)" }
            ?? "Workspace picker"

        let presentation = model.modelPresentation
        let modelTitle = shortModelName(model.effectiveModelId ?? presentation.pillText)
        let displayed = presentation.displayModelId
        let catalogModel = ModelCatalogLookup.model(matching: displayed, in: model.connection.chatState.cachedModels)
        stackedModelPill.apply(
            title: modelTitle,
            icon: displayed.map { id in
                catalogModel?.providerName?.trimmedNonEmpty.map { EntityIcon.image(.modelNamed(id, $0), size: 11) }
                    ?? EntityIcon.image(.model(id), size: 11)
            } ?? presentation.pillProvider.map { EntityIcon.image(.provider($0), size: 11) },
            tint: colors.fg,
            showsChevron: true,
            colors: colors
        )
        stackedModelPill.accessibilityValue = modelTitle

        let level = model.thinkingLevel
        stackedThinkingPill.apply(
            title: level.compactTitle,
            icon: UIImage(systemName: "sparkle"),
            tint: thinkingTint,
            showsChevron: true,
            colors: colors
        )
        stackedThinkingPill.accessibilityValue = level.displayTitle
    }

    /// The compact bar's panel opens and closes with the field. The flag flips
    /// at once; only the layout around it animates, and not with Reduce Motion.
    private func setStackedPanelHidden(_ hidden: Bool) {
        guard stackedPanel.isHidden != hidden else { return }
        guard model.configuration.presentation == .compact, view.window != nil,
              !UIAccessibility.isReduceMotionEnabled else {
            stackedPanel.isHidden = hidden
            return
        }
        UIView.animate(
            withDuration: 0.18,
            delay: 0,
            options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
            self.stackedPanel.isHidden = hidden
            self.view.superview?.layoutIfNeeded()
        }
    }

    // MARK: - Workspace

    func workspaceIcon() -> UIImage {
        let workspace = model.selectedWorkspace
        // The Guided pill stepped its content back for the mark; main drew a 12 pt
        // icon in a 16 pt canvas.
        return EntityIcon.image(
            ProjectIcons.entity(of: workspace, on: model.connection),
            size: 16,
            contentSize: 12,
            assets: model.selectedServerIconAssetCache
        )
    }

    /// The server's workspaces, the selected one checked.
    func workspaceMenu() -> UIMenu {
        let selectedId = model.selectedWorkspace?.id
        let prefix = model.identifierPrefix
        let assets = model.selectedServerIconAssetCache
        return UIMenu(children: model.workspaces.map { workspace in
            UIAction.choice(
                workspace.name,
                ProjectIcons.entity(of: workspace, on: model.connection),
                selected: workspace.id == selectedId,
                assets: assets,
                id: "\(prefix).workspace.\(workspace.id)"
            ) { [weak self] in
                self?.model.selectWorkspace(workspace)
            }
        })
    }
}
