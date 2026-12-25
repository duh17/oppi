import UIKit

/// An option seen large, with the choice pinned below it: its picture or details page in the
/// full-screen reader, or its file in the viewer every file opens in (a page in its sandbox).
///
/// ```
/// ┌──────────────────────────────────────┐
/// │ ⌄                            …       │ the reader's or viewer's own bar
/// │ the picture, page, document or diff  │ a swipe turns a picture's page
/// ├──────────────────────────────────────┤
/// │ Glass house                          │
/// │ Says what the app is about           │
/// │ ‹  2 of 3  ›               [Choose]  │ previous and next option
/// └──────────────────────────────────────┘
/// ```
///
/// It pages across the question's options that open, so the person can compare them before
/// picking. Choose on a single-choice question closes the page and then picks as a tap on the
/// row would (`onChoose`); on a multi-choice question it toggles the option and stays.
@MainActor
final class AskOptionDetailViewController: UIViewController, RouterModalContainer, LinksOpenAbove {
    var onDismissed: (() -> Void)?

    private let question: AskQuestion
    /// The question's options that open, in order.
    private let pages: [AskOption]
    private var index: Int
    private var colors: ComposerThemeColors
    private let resourceAccess: MarkdownResourceAccess
    private let isSelected: (AskOption) -> Bool
    private let onChoose: (AskOption) -> Void
    /// A single choice waits until the page has closed, so the answer (which
    /// may send the Ask and close the sheet under it) runs on a settled stack.
    private var pendingChoice: AskOption?

    private var page: UIViewController?
    private var themeObserver: NSObjectProtocol?
    private let readerSlot = UIView()
    private let bar = UIView()
    private let divider = UIView()
    private let titleLabel = UILabel()
    private let reasonLabel = UILabel()
    private let positionLabel = UILabel()
    private lazy var swipes = [UISwipeGestureRecognizer.Direction.left, .right].map { direction in
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
        swipe.direction = direction
        return swipe
    }
    private let chooseButton = UIButton(type: .system)
    private lazy var previousButton = makePageButton(step: -1)
    private lazy var nextButton = makePageButton(step: 1)

    private init(
        question: AskQuestion,
        pages: [AskOption],
        index: Int,
        colors: ComposerThemeColors,
        resourceAccess: MarkdownResourceAccess,
        isSelected: @escaping (AskOption) -> Bool,
        onChoose: @escaping (AskOption) -> Void
    ) {
        self.question = question
        self.pages = pages
        self.index = index
        self.colors = colors
        self.resourceAccess = resourceAccess
        self.isSelected = isSelected
        self.onChoose = onChoose
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Opens `option`'s page over `presenter`, as a large viewer like the
    /// chat's own readers. Nil when the option has nothing to open.
    @discardableResult
    static func present(
        option: AskOption,
        question: AskQuestion,
        colors: ComposerThemeColors,
        resourceAccess: MarkdownResourceAccess,
        isSelected: @escaping (AskOption) -> Bool,
        from presenter: UIViewController,
        onChoose: @escaping (AskOption) -> Void
    ) -> AskOptionDetailViewController? {
        let pages = question.options.filter(\.opensLarge)
        guard let index = pages.firstIndex(where: { $0.value == option.value }) else { return nil }
        let detail = AskOptionDetailViewController(
            question: question,
            pages: pages,
            index: index,
            colors: colors,
            resourceAccess: resourceAccess,
            isSelected: isSelected,
            onChoose: onChoose
        )
        AppHaptics.toolbarExpansion()
        Router.present(detail, presentation: .largeViewer(over: presenter.view), from: presenter)
        return detail
    }

    private var option: AskOption { pages[index] }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "ask.detail"
        buildBar()
        for swipe in swipes { readerSlot.addGestureRecognizer(swipe) }
        readerSlot.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(readerSlot)
        NSLayoutConstraint.activate([
            readerSlot.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            readerSlot.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            readerSlot.topAnchor.constraint(equalTo: view.topAnchor),
            readerSlot.bottomAnchor.constraint(equalTo: bar.topAnchor),
        ])
        applyTheme()
        showPage()
        themeObserver = NotificationCenter.default.addObserver(
            forName: .oppiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
                self?.applyTheme()
                self?.applyBar()
            }
        }
    }

    isolated deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        overrideUserInterfaceStyle = ThemeRuntimeState.currentThemeID().preferredColorScheme == .light ? .light : .dark
        view.backgroundColor = AskStyle.largePage(colors)
        bar.backgroundColor = AskStyle.largePage(colors)
        divider.backgroundColor = AskStyle.hairline(colors)
        titleLabel.textColor = AskStyle.text(colors)
        positionLabel.textColor = AskStyle.quiet(colors)
        for button in [previousButton, nextButton] { button.configuration?.baseForegroundColor = AskStyle.accent(colors) }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        if let choice = pendingChoice {
            pendingChoice = nil
            onChoose(choice)
        }
        if let onDismissed {
            self.onDismissed = nil
            onDismissed()
        }
    }

    // MARK: Build

    private func buildBar() {
        for view in [bar, divider] {
            view.translatesAutoresizingMaskIntoConstraints = false
            self.view.addSubview(view)
        }
        titleLabel.font = AskStyle.largeTitle
        for label in [titleLabel, reasonLabel] {
            label.numberOfLines = 0
            // A page that ends at the keyboard (a PDF, a table) pulls at its own bottom edge, and so at this bar.
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        positionLabel.font = AskStyle.largePosition
        for view in [positionLabel, chooseButton] {
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        chooseButton.accessibilityIdentifier = "ask.detail.choose"
        chooseButton.addAction(UIAction { [weak self] _ in self?.choose() }, for: .touchUpInside)

        let controls = UIStackView(arrangedSubviews: [previousButton, positionLabel, nextButton, UIView(), chooseButton])
        controls.alignment = .center
        controls.spacing = 4
        // The arrows' glyphs, not their touch squares, stand on the words' edge.
        controls.isLayoutMarginsRelativeArrangement = true
        controls.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: -14, bottom: 0, trailing: 0)
        let row = UIStackView(arrangedSubviews: [titleLabel, reasonLabel, controls])
        row.axis = .vertical
        row.setCustomSpacing(8, after: titleLabel)
        row.setCustomSpacing(8, after: reasonLabel)
        row.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(row)

        let hairline = 1 / max(traitCollection.displayScale, 1)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            divider.topAnchor.constraint(equalTo: bar.topAnchor),
            divider.heightAnchor.constraint(equalToConstant: hairline),
            row.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: AskStyle.pageEdge),
            row.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -AskStyle.pageEdge),
            row.topAnchor.constraint(equalTo: bar.topAnchor, constant: AskStyle.pageBarTop),
            row.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -10),
            chooseButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    /// Previous and next option sit under the option's name, always in reach;
    /// the reader's own bar is full on a phone and would fold them into its menu.
    private func makePageButton(step: Int) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(
            systemName: step < 0 ? "chevron.left" : "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)
        )
        let button = UIButton(configuration: config)
        button.accessibilityLabel = step < 0 ? "Previous option" : "Next option"
        button.accessibilityIdentifier = step < 0 ? "ask.detail.previous" : "ask.detail.next"
        button.addAction(UIAction { [weak self] _ in self?.turnPage(step) }, for: .touchUpInside)
        button.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
        ])
        return button
    }

    // MARK: Pages

    @objc private func swiped(_ swipe: UISwipeGestureRecognizer) {
        turnPage(swipe.direction == .left ? 1 : -1)
    }

    private func turnPage(_ step: Int) {
        let next = index + step
        guard pages.indices.contains(next) else { return }
        AppHaptics.selectionChanged()
        index = next
        showPage()
        UIAccessibility.post(notification: .screenChanged, argument: titleLabel)
    }

    /// A reader shows one body, so a new page is a new one.
    private func showPage() {
        if let page {
            page.willMove(toParent: nil)
            page.view.removeFromSuperview()
            page.removeFromParent()
        }
        let file = option.file.flatMap { $0.isImage ? nil : fileScreen($0) }
        // Inside a document a sideways drag is the document's.
        for swipe in swipes { swipe.isEnabled = file == nil && pages.count > 1 }
        let page = file ?? FullScreenCodeViewController(
            content: .markdown(content: Self.markdown(of: option), filePath: nil, resourceAccess: resourceAccess)
        )
        self.page = page
        addChild(page)
        page.view.translatesAutoresizingMaskIntoConstraints = false
        readerSlot.addSubview(page.view)
        NSLayoutConstraint.activate([
            page.view.leadingAnchor.constraint(equalTo: readerSlot.leadingAnchor),
            page.view.trailingAnchor.constraint(equalTo: readerSlot.trailingAnchor),
            page.view.topAnchor.constraint(equalTo: readerSlot.topAnchor),
            page.view.bottomAnchor.constraint(equalTo: readerSlot.bottomAnchor),
        ])
        page.didMove(toParent: self)
        applyBar()
    }

    /// The viewer a link to the file opens; nil where the app can't tell whose file it is.
    private func fileScreen(_ file: ArtifactFile) -> UIViewController? {
        let identity = resourceAccess.identity
        guard let root = AppRootEnvironment.near(presentingViewController ?? self),
              let serverID = identity.serverID, let workspaceID = identity.workspaceID else { return nil }
        let screen = WorkspaceLinkedFileViewController(
            target: file.isHostFile
                ? .hostFile(serverId: serverID, workspaceId: workspaceID, path: file.path, sourceSessionId: identity.sessionID)
                : .workspaceFile(
                    serverId: serverID, workspaceId: workspaceID, worktreeId: identity.worktreeId,
                    path: file.path, sourceSessionId: identity.sessionID
                ),
            root: root
        )
        screen.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        })
        return RouterNavigationController(rootViewController: screen)
    }

    /// The option's picture or clip, or its own page. An option with a file has a page too, for an
    /// app that knows no files; it only links to a clip.
    static func markdown(of option: AskOption) -> String {
        guard let file = option.file, file.isImage else { return option.detailMarkdown ?? "" }
        let path = file.path.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "/._-~"))) ?? file.path
        return "![](\(path))"
    }

    private func applyBar() {
        titleLabel.text = option.label
        reasonLabel.attributedText = option.reasonLine(font: AskStyle.reason(.expanded), colors: colors, isPicked: false)
        reasonLabel.isHidden = reasonLabel.attributedText == nil
        positionLabel.text = "\(index + 1) of \(pages.count)"
        positionLabel.accessibilityLabel = "Option \(index + 1) of \(pages.count)"
        positionLabel.isHidden = pages.count <= 1
        // One page has nowhere to go; at an end, the control stays put but dims.
        for button in [previousButton, nextButton] { button.isHidden = pages.count <= 1 }
        previousButton.isEnabled = index > 0
        nextButton.isEnabled = index < pages.count - 1

        let selected = isSelected(option)
        let title: String
        if question.multiSelect {
            title = selected ? "Selected" : "Select"
        } else {
            title = selected ? "Chosen" : "Choose"
        }
        chooseButton.configuration = AskStyle.button(
            selected ? .normal : .main, title: title, symbol: selected ? "checkmark" : nil, colors
        )
        chooseButton.accessibilityLabel = question.multiSelect ? "Select \(option.label)" : "Choose \(option.label)"
        chooseButton.accessibilityValue = selected ? "Selected" : "Not selected"
    }

    // MARK: Choose

    private func choose() {
        let option = option
        if question.multiSelect {
            onChoose(option)
            applyBar()
            return
        }
        pendingChoice = option
        Router.finish(self)
    }
}
