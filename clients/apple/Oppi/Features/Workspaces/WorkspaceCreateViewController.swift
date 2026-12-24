import UIKit

/// New Workspace: pick a project on a server (or enter a folder path), then
/// confirm name, folder, icon, and options. "Create with Oppi" opens the guided
/// composer for the same server instead.
///
/// Presented by the router as a sheet in its own navigation controller
/// (`.sheet.inNavigation()`). The form's state is `WorkspaceCreateModel`.
///
/// A `ListScreenController`: the base owns the list, its headings and footers,
/// its theme, and the redraw that leaves a row alone until what it draws
/// changes. The form has no load of its own: every row is the draft in
/// `model`, and the model's own scans fill the project and folder rows. The name
/// and description rows are keyed by what they draw, never by their text, so
/// typing never reconfigures the field it is typed in; the folder row is keyed by
/// the path it shows, which the page itself writes (a suggestion, a created
/// folder).
@MainActor
final class WorkspaceCreateViewController: ListScreenController<
    WorkspaceCreateViewController.Section,
    WorkspaceCreateViewController.Item
> {
    enum Section: Hashable, Sendable {
        case intro, oppi, sandbox, entry, scan, projects
        case name, folder, appearance, skills, options, advanced, submit
    }

    enum Item: Hashable, Sendable {
        case intro, createWithOppi, sandbox, manual, blank
        case scanning, scanError, noProjects, project(String)
        case name, folderFixed, folderField, folderCheck, suggestionsLabel, suggestion(String)
        case icon, noSkills, skill(String)
        case gitStatus, showAdvanced, description, submit
    }

    let model: WorkspaceCreateModel
    private let root: AppRootEnvironment
    private let onCreate: ((Workspace) -> Void)?
    private var appliedStep: WorkspaceCreateStep?
    private let iconPicker = RouterModalPresenter()
    private var showsIconPicker = false {
        didSet { setNeedsUpdateProperties() }
    }
    private weak var guidedSheet: GuidedControlSessionViewController?
    private var createTask: Task<Void, Never>?

    private lazy var cancelItem: UIBarButtonItem = {
        let close = UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        }
        guard model.isGuidedFirstWorkspace else {
            return UIBarButtonItem(systemItem: .cancel, primaryAction: close)
        }
        let item = UIBarButtonItem(image: UIImage(systemName: "xmark"), primaryAction: close)
        item.accessibilityLabel = "Not Now"
        return item
    }()

    private lazy var createItem: UIBarButtonItem = {
        let item = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.create() })
        item.accessibilityLabel = "Create"
        item.accessibilityIdentifier = "workspace.create.submit"
        return item
    }()

    private lazy var creatingItem: UIBarButtonItem = {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        spinner.accessibilityLabel = "Creating"
        return UIBarButtonItem(customView: spinner)
    }()

    init(
        root: AppRootEnvironment,
        server: PairedServer,
        presentation: WorkspaceCreatePresentation = .standard,
        prefillName: String? = nil,
        prefillPath: String? = nil,
        onCreate: ((Workspace) -> Void)? = nil
    ) {
        self.root = root
        self.onCreate = onCreate
        model = WorkspaceCreateModel(
            server: server,
            coordinator: root.coordinator,
            presentation: presentation,
            prefillName: prefillName,
            prefillPath: prefillPath
        )
        super.init(
            title: model.navigationTitle,
            listIdentifier: "workspace.create.list",
            headers: true,
            footers: true,
            endsAtKeyboard: true,
            dismissesKeyboardOnDrag: true
        )
        traitOverrides.appRootEnvironment = root
        navigationItem.largeTitleDisplayMode = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        createTask?.cancel()
        model.stop()
    }

    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        // A row that rearranges (the folder check) re-measures.
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        navigationItem.leftBarButtonItem = cancelItem
        iconPicker.anchor = self
        // The icon picker's style follows the size classes.
        registerForTraitChanges([UITraitHorizontalSizeClass.self, UITraitVerticalSizeClass.self]) { (screen: Self, _) in
            screen.setNeedsUpdateProperties()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // The scan of the server's folders is the model's own: the form has
        // nothing for the kit to load.
        model.start()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        iconPicker.sync()
    }

    override func updateProperties() {
        super.updateProperties()
        title = model.navigationTitle
        ListScreen.setBarItems(trailing: trailingItems(), leading: [cancelItem], on: navigationItem)
        createItem.isEnabled = model.canCreate
        let previous = appliedStep
        appliedStep = model.step
        if let previous, previous != model.step {
            // The other step opens at its top. The pass that swapped the rows does
            // not lay the screen out, so the reset happens here: waiting for the
            // next layout would spend it on whatever moves the view first, which is
            // the keyboard rising.
            collectionView.setContentOffset(
                CGPoint(x: 0, y: -collectionView.adjustedContentInset.top),
                animated: false
            )
            view.setNeedsLayout()
        }
        updateIconPicker()
    }

    private func trailingItems() -> [UIBarButtonItem] {
        guard model.step == .configure else { return [] }
        return [model.isCreating ? creatingItem : createItem]
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        var sections: [ListSection<Section, Item>] = []
        func add(_ section: Section, _ items: [Item]) {
            guard !items.isEmpty else { return }
            sections.append(ListSection(section, header: header(section), footer: footer(section), items: items))
        }

        if model.isGuidedFirstWorkspace { add(.intro, [.intro]) }
        if model.oppiConnection != nil, !model.isProject { add(.oppi, [.createWithOppi]) }
        if model.offersSandbox { add(.sandbox, [.sandbox]) }
        switch model.step {
        case .pickProject:
            add(.entry, model.sandboxMode || model.isProject ? [.manual] : [.manual, .blank])
            if model.isLoadingDirectories {
                add(.scan, [.scanning])
            } else if model.directoriesError != nil {
                add(.scan, [.scanError])
            } else if model.directories.isEmpty {
                add(.scan, [.noProjects])
            } else {
                add(.projects, Self.unique(model.directories.map(\.id)).map(Item.project))
            }
        case .configure:
            add(.name, [.name])
            var folder: [Item] = [model.isHostMountFromProjectPicker ? .folderFixed : .folderField]
            if model.folderCheck != .none { folder.append(.folderCheck) }
            if !model.isHostMountFromProjectPicker, !model.hostMountCompletions.isEmpty {
                folder.append(.suggestionsLabel)
                folder += Self.unique(model.hostMountCompletions.map(\.id)).map(Item.suggestion)
            }
            add(.folder, folder)
            if !model.isProject {
                add(.appearance, [.icon])
                let skills = model.skills
                add(.skills, skills.isEmpty ? [.noSkills] : Self.unique(skills.map(\.id)).map(Item.skill))
                if model.offersGit { add(.options, [.gitStatus]) }
                add(.advanced, [model.showAdvanced ? .description : .showAdvanced])
            }
            add(.submit, [.submit])
        }
        return sections
    }

    /// A snapshot traps on a repeated item identifier, so a response that
    /// repeats an id shows its first.
    private static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// Every value a row is drawn from, so a change re-draws only that row. A
    /// field the person types in is keyed by what it draws and never by its text,
    /// so a pass that adds, moves, or rewrites another row leaves it alone, with
    /// its caret and its keyboard.
    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .intro: AnyHashable(model.step == .pickProject)
        case .sandbox: AnyHashable(model.sandboxMode)
        case .scanError: AnyHashable(model.directoriesError)
        // The folder mode picks Name's Return target (next field or done).
        case .name: AnyHashable(model.isHostMountFromProjectPicker)
        // The folder field shows what a suggestion or a checked path wrote.
        case .folderFixed, .folderField: AnyHashable(model.hostMount)
        case .folderCheck:
            AnyHashable([
                AnyHashable(model.folderCheck),
                AnyHashable(model.hostPathPendingCreation == model.trimmedHostMount),
                AnyHashable(model.isCreatingHostDirectory),
            ])
        case .icon: AnyHashable(model.icon)
        case .skill(let id): AnyHashable(model.skills.first { $0.id == id }.map { [$0.name, $0.description] })
        case .gitStatus: AnyHashable(model.gitStatusEnabled)
        // Typing in the description redraws nothing: the field shows itself.
        case .description: AnyHashable(0)
        case .submit: AnyHashable([AnyHashable(model.canCreate), AnyHashable(model.isCreating)])
        case .createWithOppi, .manual, .blank, .scanning, .noProjects, .project, .suggestionsLabel,
             .suggestion, .noSkills, .showAdvanced:
            AnyHashable(0)
        }
    }

    // MARK: - Headers and footers

    private func header(_ section: Section) -> String? {
        switch section {
        case .projects: model.isProject ? "Folders on \(model.server.name)" : "Projects on \(model.server.name)"
        case .folder: model.isProject ? "Project Folder" : "Workspace Folder"
        case .appearance: "Appearance"
        case .skills: "Pi Skills"
        case .advanced: model.showAdvanced ? "Optional" : nil
        case .intro, .oppi, .sandbox, .entry, .scan, .name, .options, .submit: nil
        }
    }

    private func footer(_ section: Section) -> String? {
        switch section {
        case .sandbox:
            guard model.sandboxMode else { return nil }
            return model.step == .pickProject
                ? "Isolated micro-VM. Pick a project to mount."
                : "Runs in an isolated micro-VM. Secrets and network are controlled by the server."
        case .scan:
            guard model.isGuidedFirstWorkspace else {
                return model.directoriesError == nil && !model.isLoadingDirectories
                    ? "Checked: ~/workspace, ~/projects, ~/src, ~/code, ~/Developer"
                    : nil
            }
            if model.isLoadingDirectories { return nil }
            if model.directoriesError != nil {
                return "You can still enter an existing folder path or leave the folder empty and Oppi creates one."
            }
            return "Checked: ~/workspace, ~/projects, ~/src, ~/code, ~/Developer\nThat’s okay. Enter an existing folder path or leave the folder empty and Oppi creates one."
        case .folder:
            return model.folderFooter
        case .skills:
            return "New sessions load skills, extensions, prompts, and themes from Pi user and project settings for this folder."
        case .options:
            return "Shows branch, changed files, and line stats above the chat."
        case .intro, .oppi, .entry, .projects, .name, .appearance, .advanced, .submit:
            return nil
        }
    }

    // MARK: - Cells

    private lazy var fieldRow = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, item in
        self?.configureField(cell, item: item)
    }

    private lazy var checkRow = UICollectionView.CellRegistration<WorkspaceFolderCheckCell, Item> { [weak self] cell, _, _ in
        self?.configureFolderCheck(cell)
    }

    override func prepareRegistrations() {
        _ = (fieldRow, checkRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .createWithOppi, .manual, .blank, .project, .suggestion, .icon, .showAdvanced, .submit:
            // A row that acts is one button in the kit's theme card.
            cardCell(for: item, at: indexPath)
        case .name, .folderField, .description:
            collectionView.dequeueConfiguredReusableCell(using: fieldRow, for: indexPath, item: item)
        case .folderCheck:
            collectionView.dequeueConfiguredReusableCell(using: checkRow, for: indexPath, item: item)
        default:
            super.dequeue(item, at: indexPath)
        }
    }

    /// Rows that do nothing on tap: text, switches, and the fixed folder.
    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        let palette = palette
        var content = UIListContentConfiguration.cell()
        cell.accessories = []
        cell.accessibilityIdentifier = nil
        switch item {
        case .intro:
            content = .subtitleCell()
            let guidedPick = model.step == .pickProject
            content.text = guidedPick ? "Create your first workspace" : "Almost there"
            content.textProperties.font = .scaled(.headline)
            content.textProperties.color = palette.ui.fg
            content.secondaryText = guidedPick
                ? "A workspace tells Oppi which folder to work in. Pick a project on \(model.server.name), enter a folder path manually, or leave the folder empty and Oppi creates one if you just want to explore the app."
                : "Review the workspace settings, then create it. Oppi will open the workspace next so you can start your first session."
            content.secondaryTextProperties.font = .scaled(.subheadline)
            content.secondaryTextProperties.color = palette.ui.comment
        case .sandbox:
            content.text = "Sandbox"
            content.textProperties.color = palette.ui.fg
            cell.accessories = [.settingsToggle(model.sandboxMode, identifier: "workspace.create.sandbox", label: "Sandbox", reusing: cell) { [weak self] in
                self?.model.sandboxMode = $0
            }]
        case .scanning:
            content.text = "Looking for folders…"
            content.textProperties.color = palette.ui.comment
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessories = [.customView(configuration: .init(customView: spinner, placement: .leading()))]
        case .scanError:
            content.text = model.directoriesError
            content.textProperties.color = palette.ui.orange
            content.image = UIImage(systemName: "exclamationmark.triangle")
            content.imageProperties.tintColor = palette.ui.orange
        case .noProjects:
            content.text = "No folders found in the usual places."
            content.textProperties.color = palette.ui.comment
        case .folderFixed:
            content = .valueCell()
            content.text = "Folder"
            content.textProperties.color = palette.ui.fg
            content.secondaryText = model.hostMount
            content.secondaryTextProperties.font = .scaledMonospaced(.body)
            content.secondaryTextProperties.color = palette.ui.comment
            content.secondaryTextProperties.numberOfLines = 0
            let change = UIButton(type: .system)
            var config = UIButton.Configuration.plain()
            config.title = "Change"
            config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 8, bottom: 10, trailing: 0)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = UIFont.scaled(.caption1)
                return outgoing
            }
            change.configuration = config
            change.accessibilityIdentifier = "workspace.create.changeFolder"
            change.addAction(UIAction { [weak self] _ in self?.model.changeProject() }, for: .touchUpInside)
            cell.accessories = [.customView(configuration: .init(customView: change, placement: .trailing()))]
        case .suggestionsLabel:
            content.text = "Suggestions"
            content.textProperties.font = .scaled(.caption1, .semibold)
            content.textProperties.color = palette.ui.comment
        case .noSkills:
            content.text = "No Pi skills discovered for this folder yet."
            content.textProperties.color = palette.ui.comment
        case .skill(let id):
            guard let skill = model.skills.first(where: { $0.id == id }) else { break }
            content = .subtitleCell()
            content.text = skill.name
            content.textProperties.color = palette.ui.fg
            content.secondaryText = skill.description
            content.secondaryTextProperties.font = .scaled(.caption1)
            content.secondaryTextProperties.color = palette.ui.comment
            content.secondaryTextProperties.numberOfLines = 2
        case .gitStatus:
            content.text = "Show Changes in Chat"
            content.textProperties.color = palette.ui.fg
            cell.accessories = [.settingsToggle(model.gitStatusEnabled, identifier: "workspace.create.gitStatus", label: "Show Changes in Chat", reusing: cell) { [weak self] in
                self?.model.gitStatusEnabled = $0
            }]
        case .createWithOppi, .manual, .blank, .project, .name, .folderField, .folderCheck, .suggestion,
             .icon, .showAdvanced, .description, .submit:
            break
        }
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
    }

    /// Rows whose one accessibility element is a button.
    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        var content = UIListContentConfiguration.cell()
        var identifier = ""
        var label: String?
        var value: String?
        var hint: String?
        var enabled = true
        var accessories: [UICellAccessory] = []
        var action: () -> Void = {}
        switch item {
        case .createWithOppi:
            content = .subtitleCell()
            content.image = UIImage(systemName: "text.bubble")
            content.imageProperties.tintColor = palette.ui.blue
            content.text = "Create with Oppi"
            content.textProperties.color = palette.ui.fg
            content.secondaryText = "Describe it and Oppi sets it up."
            content.secondaryTextProperties.font = .scaled(.subheadline)
            content.secondaryTextProperties.color = palette.ui.comment
            identifier = "workspace.create.createWithOppi"
            label = "Create with Oppi"
            hint = "Describe it and Oppi sets it up."
            action = { [weak self] in self?.createWithOppi() }
        case .manual:
            content.image = UIImage(systemName: "keyboard")
            content.text = "Enter Folder Path"
            content.textProperties.color = palette.ui.blue
            identifier = "workspace.create.manual"
            label = "Enter Folder Path"
            action = { [weak self] in self?.model.selectManual() }
        case .blank:
            content.image = UIImage(systemName: "folder.badge.plus")
            content.text = "Let Oppi Create a Folder"
            content.textProperties.color = palette.ui.comment
            content.imageProperties.tintColor = palette.ui.comment
            identifier = "workspace.create.blank"
            label = "Let Oppi Create a Folder"
            action = { [weak self] in self?.model.selectBlank() }
        case .project(let path):
            guard let directory = model.directories.first(where: { $0.id == path }) else { break }
            configureProject(&content, &accessories, directory: directory)
            identifier = "workspace.create.project.\(directory.path)"
            label = Self.accessibilityLabel(for: directory)
            hint = "Select project"
            action = { [weak self] in self?.model.selectProject(directory) }
        case .suggestion(let path):
            guard let completion = model.hostMountCompletions.first(where: { $0.id == path }) else { break }
            content.image = UIImage(systemName: "folder")
            content.imageProperties.tintColor = palette.ui.comment
            content.text = completion.path
            content.textProperties.font = .scaledMonospaced(.caption1)
            content.textProperties.color = palette.ui.fg
            identifier = "workspace.create.suggestion.\(completion.path)"
            label = completion.path
            hint = "Use this folder"
            action = { [weak self] in
                // The field takes the completion's path; one still being edited
                // would keep showing the prefix the user typed.
                self?.view.endEditing(true)
                self?.model.applyHostMountCompletion(completion)
            }
        case .icon:
            content.text = "Icon"
            content.textProperties.color = palette.ui.fg
            // The picker opens as a sheet, so the row carries no disclosure chevron.
            let icon = IconChoiceUIView(frameSize: 32)
            icon.apply(
                .choice(model.icon, purpose: .workspace, sandbox: false),
                assetCache: model.oppiConnection?.iconAssetCache
            )
            accessories = [.customView(configuration: .init(customView: icon, placement: .trailing()))]
            identifier = "workspace.create.icon"
            label = "Workspace icon"
            value = IconPickerPurpose.workspace.description(model.icon)
            hint = "Opens the icon picker"
            action = { [weak self] in self?.showsIconPicker = true }
        case .showAdvanced:
            content.text = "Show Advanced Options"
            content.textProperties.font = .scaled(.subheadline)
            content.textProperties.color = palette.ui.blue
            identifier = "workspace.create.showAdvanced"
            label = "Show Advanced Options"
            action = { [weak self] in self?.model.showAdvancedOptions() }
        case .submit:
            content.textProperties.alignment = .center
            enabled = model.canCreate
            content.textProperties.color = enabled ? palette.blue : palette.comment
            if model.isCreating {
                content.text = "Creating…"
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                accessories = [.customView(configuration: .init(customView: spinner, placement: .leading()))]
                label = "Creating"
            } else {
                let title = model.isProject ? "Create Project" : "Create Workspace"
                content.text = title
                content.textProperties.font = .scaled(.body, .semibold)
                label = title
            }
            identifier = "workspace.create.submit.form"
            action = { [weak self] in self?.create() }
        default:
            break
        }
        content.textProperties.numberOfLines = 0
        ListScreen.buttonRow(
            cell,
            identifier: identifier,
            label: label,
            value: value,
            hint: hint,
            enabled: enabled,
            action: action
        )
        cell.accessories = accessories
        cell.contentConfiguration = content
    }

    private func configureProject(
        _ content: inout UIListContentConfiguration,
        _ accessories: inout [UICellAccessory],
        directory: HostDirectory
    ) {
        let palette = palette
        content = .subtitleCell()
        content.image = UIImage(systemName: directory.projectTypeIcon)
        content.imageProperties.tintColor = palette.ui.blue
        content.text = directory.name
        content.textProperties.font = .scaled(.body, .medium)
        content.textProperties.color = palette.ui.fg
        content.secondaryText = [directory.path, directory.language].compactMap { $0 }.joined(separator: " · ")
        content.secondaryTextProperties.font = .scaled(.caption1)
        content.secondaryTextProperties.color = palette.ui.comment
        func badge(_ symbol: String, _ color: UIColor) -> UICellAccessory {
            let image = UIImageView(image: UIImage(systemName: symbol))
            image.tintColor = color
            image.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2)
            return .customView(configuration: .init(customView: image, placement: .trailing()))
        }
        if directory.isGitRepo { accessories.append(badge("arrow.triangle.branch", palette.ui.green)) }
        if directory.hasAgentsMd { accessories.append(badge("doc.text", palette.ui.orange)) }
    }

    static func accessibilityLabel(for directory: HostDirectory) -> String {
        var parts = [directory.name]
        if let language = directory.language {
            parts.append(language)
        }
        if directory.isGitRepo {
            parts.append("Git repository")
        }
        if directory.hasAgentsMd {
            parts.append("Has agent configuration")
        }
        parts.append(directory.path)
        return parts.joined(separator: ", ")
    }

    private func configureField(_ cell: SSHTerminalTextFieldCell, item: Item) {
        let fg = palette.ui.fg
        switch item {
        case .name:
            let goesToFolder = !model.isHostMountFromProjectPicker
            cell.configure(
                text: model.name,
                placeholder: "Required",
                identifier: "workspace.create.name",
                label: "Name",
                autocapitalization: .sentences,
                textColor: fg,
                labelColor: fg,
                returnKey: goesToFolder ? .next : .done,
                onReturn: { [weak self] in
                    if goesToFolder { self?.focusFolderField() } else { self?.view.endEditing(true) }
                },
                onChange: { [weak self] in self?.model.name = $0 }
            )
            cell.textField.accessibilityLabel = "Name"
        case .folderField:
            cell.configure(
                text: model.hostMount,
                placeholder: "~/workspace/project (must exist)",
                identifier: "workspace.create.hostMount",
                label: "Folder",
                monospaced: true,
                textColor: fg,
                labelColor: fg,
                returnKey: .done,
                onReturn: { [weak self] in self?.view.endEditing(true) },
                onChange: { [weak self] in self?.model.setHostMount($0) }
            )
            cell.textField.accessibilityLabel = "Folder"
        case .description:
            cell.configure(
                text: model.description,
                placeholder: "Description",
                identifier: "workspace.create.description",
                autocapitalization: .sentences,
                autocorrection: .default,
                textColor: fg,
                returnKey: .done,
                onReturn: { [weak self] in self?.view.endEditing(true) },
                onChange: { [weak self] in self?.model.description = $0 }
            )
            cell.textField.accessibilityLabel = "Description"
        default:
            break
        }
    }

    /// Return in Name moves on to the folder field, where there is one.
    private func focusFolderField() {
        guard let path = indexPath(for: .folderField),
              let cell = collectionView.cellForItem(at: path) as? SSHTerminalTextFieldCell else { return }
        // After a long test run in one process, UIKit has been seen to refuse this first
        // call after already resigning Name, so giving up would close the keyboard. An
        // immediate second call succeeds. Root cause unknown.
        if !cell.textField.becomeFirstResponder() {
            cell.textField.becomeFirstResponder()
        }
    }

    private func configureFolderCheck(_ cell: WorkspaceFolderCheckCell) {
        let folder = model.trimmedHostMount
        cell.configure(
            check: model.folderCheck,
            isConfirming: model.hostPathPendingCreation == folder,
            isCreating: model.isCreatingHostDirectory,
            serverName: model.server.name,
            palette: palette,
            identifierPrefix: "workspace.create",
            onRequestCreate: { [weak self] in self?.model.hostPathPendingCreation = folder },
            onConfirm: { [weak self] in
                guard let self else { return }
                // The server's resolved path replaces the typed one; a field still
                // being edited would keep showing the old text.
                view.endEditing(true)
                let model = model
                Task { [weak self] in
                    await model.createHostDirectoryFromPendingPath()
                    self?.showError()
                }
            },
            onCancel: { [weak self] in self?.model.hostPathPendingCreation = nil }
        )
    }

    // MARK: - Actions

    private func create() {
        guard createTask == nil, model.canCreate else { return }
        createTask = Task { [weak self] in
            guard let self else { return }
            defer { createTask = nil }
            guard let workspace = await model.create() else { return showError() }
            onCreate?(workspace)
            Router.finish(self)
        }
    }

    /// Says why a create failed over the form, wherever it is scrolled and whatever the keyboard covers.
    private func showError() {
        guard let error = model.error else { return }
        errorAlerts.show(title: String(localized: "Not Created"), message: error)
    }

    /// Opens the guided composer for the server this sheet creates on, not the
    /// active one. A prepared session closes both sheets and opens the session.
    private func createWithOppi() {
        guard guidedSheet == nil, let connection = model.oppiConnection else { return }
        let sheet = GuidedControlSessionViewController(
            configuration: GuidedControlComposerConfiguration(
                domain: .workspaces,
                intent: .create,
                placeholder: "Describe the workspace you want…"
            ),
            root: root,
            connection: { connection },
            onSessionPrepared: { [weak self] target in self?.guidedSessionPrepared(target) }
        )
        guidedSheet = sheet
        Router.present(sheet, presentation: .sheet.inNavigation(), from: self, theme: root.themeStore)
    }

    /// Closes this sheet with the guided sheet above it, then opens the session
    /// once the dismissal has started.
    private func guidedSessionPrepared(_ target: WorkspaceSessionNavTarget) {
        let navigation = root.navigation
        Router.finish(self)
        Task { @MainActor in
            await Task.yield()
            navigation.open(.chat(target))
        }
    }

    // MARK: - Icon picker

    private func updateIconPicker() {
        let model = model
        iconPicker.update(
            id: showsIconPicker ? "icon-picker" : nil,
            presentation: .iconPicker(for: traitCollection),
            root: root,
            clear: { [weak self] in self?.showsIconPicker = false },
            // A pick lands in the form; Create sends it with the workspace.
            screen: {
                .controller {
                    IconPickerViewController(source: .init(
                        purpose: .workspace,
                        savedValue: model.icon,
                        assetCache: model.oppiConnection?.iconAssetCache,
                        uploadAsset: { data, contentType in
                            try await model.uploadIconAsset(data: data, contentType: contentType).assetId
                        },
                        commit: { model.icon = $0 }
                    ))
                }
            }
        )
    }
}

/// What the folder field's check says, in the folder section: checking,
/// missing (with the confirm-before-create flow), invalid, or valid. New
/// Workspace and Workspace Details both draw it, so they validate and create
/// folders the same way.
final class WorkspaceFolderCheckCell: UICollectionViewListCell {
    private let statusImage = UIImageView()
    private let statusLabel = UILabel()
    private let detailLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let spinnerLabel = UILabel()
    private let createButton = UIButton(type: .system)
    private let confirmButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)
    private let statusRow: UIStackView
    private let creatingRow: UIStackView
    private let buttonRow: UIStackView
    private var actions: [(UIButton, UIAction)] = []

    override init(frame: CGRect) {
        statusRow = UIStackView(arrangedSubviews: [statusImage, statusLabel])
        creatingRow = UIStackView(arrangedSubviews: [spinner, spinnerLabel])
        buttonRow = UIStackView(arrangedSubviews: [createButton, confirmButton, cancelButton, UIView()])
        super.init(frame: frame)
        for row in [statusRow, creatingRow, buttonRow] {
            row.axis = .horizontal
            row.spacing = 8
        }
        statusRow.alignment = .firstBaseline
        creatingRow.alignment = .center
        buttonRow.alignment = .center
        for label in [statusLabel, detailLabel, spinnerLabel] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
            label.font = .scaled(.caption1)
        }
        statusImage.setContentHuggingPriority(.required, for: .horizontal)
        statusImage.setContentCompressionResistancePriority(.required, for: .horizontal)
        let column = UIStackView(arrangedSubviews: [statusRow, detailLabel, creatingRow, buttonRow])
        column.axis = .vertical
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            // Centered, so a row the list holds at its 44 pt minimum does not
            // stretch the status text taller than itself and push it down.
            column.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            contentView.heightAnchor.constraint(greaterThanOrEqualTo: column.heightAnchor, constant: 20),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        setActions([])
    }

    private func setActions(_ new: [(UIButton, UIAction)]) {
        for (button, action) in actions { button.removeAction(action, for: .touchUpInside) }
        actions = new
        for (button, action) in new { button.addAction(action, for: .touchUpInside) }
    }

    private func style(_ button: UIButton, title: String, image: String?, prominent: Bool, identifier: String) {
        var config = prominent ? UIButton.Configuration.borderedProminent() : UIButton.Configuration.bordered()
        config.buttonSize = .small
        config.title = title
        config.image = image.flatMap { UIImage(systemName: $0) }
        config.imagePadding = 4
        button.configuration = config
        button.accessibilityIdentifier = identifier
        button.accessibilityLabel = title
    }

    func configure(
        check: WorkspaceFolderCheck,
        isConfirming: Bool,
        isCreating: Bool,
        serverName: String,
        palette: ThemePalette,
        identifierPrefix: String,
        onRequestCreate: @escaping () -> Void,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        let comment = palette.ui.comment
        let status: (symbol: String, text: String, color: UIColor)?
        switch check {
        case .none: status = nil
        case .checking: status = ("clock", "Checking folder\u{2026}", comment)
        case .missing: status = ("folder.badge.plus", "Folder doesn\u{2019}t exist", comment)
        case .invalid(let message): status = ("exclamationmark.triangle.fill", message, palette.ui.red)
        case .valid: status = ("checkmark.circle", "Folder exists", palette.ui.green)
        }
        statusRow.isHidden = status == nil
        statusImage.image = status.flatMap { UIImage(systemName: $0.symbol) }
        statusImage.tintColor = status?.color
        statusImage.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1)
        statusLabel.text = status?.text
        statusLabel.textColor = status?.color

        let isMissing = check == .missing
        detailLabel.isHidden = !(isMissing && isConfirming)
        detailLabel.text = "Create this one folder on \(serverName)? The parent folder must already exist."
        detailLabel.textColor = comment

        let showsSpinner = isMissing && isConfirming && isCreating
        creatingRow.isHidden = !showsSpinner
        spinnerLabel.text = "Creating folder\u{2026}"
        spinnerLabel.textColor = comment
        if showsSpinner { spinner.startAnimating() } else { spinner.stopAnimating() }

        let asksToConfirm = isMissing && isConfirming && !isCreating
        createButton.isHidden = !(isMissing && !isConfirming)
        confirmButton.isHidden = !asksToConfirm
        cancelButton.isHidden = !asksToConfirm
        buttonRow.isHidden = createButton.isHidden && confirmButton.isHidden
        style(createButton, title: "Create This Folder", image: "plus", prominent: false, identifier: "\(identifierPrefix).createMissingFolder")
        style(confirmButton, title: "Create Folder", image: "plus", prominent: true, identifier: "\(identifierPrefix).confirmCreateFolder")
        style(cancelButton, title: "Cancel", image: nil, prominent: false, identifier: "\(identifierPrefix).cancelCreateFolder")
        createButton.isEnabled = !isCreating
        setActions([
            (createButton, UIAction { _ in onRequestCreate() }),
            (confirmButton, UIAction { _ in onConfirm() }),
            (cancelButton, UIAction { _ in onCancel() }),
        ])
    }
}
