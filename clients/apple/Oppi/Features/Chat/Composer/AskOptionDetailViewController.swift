import UIKit

/// An Ask option's detail page in the full-screen reader, with the choice
/// pinned below it.
///
/// ```
/// ┌──────────────────────────────────────┐
/// │ ⌄                            …       │ the reader's own bar
/// │ Markdown detail (images, links,      │ the chat's renderer, links, and
/// │ diffs, video)                        │ resource access
/// ├──────────────────────────────────────┤
/// │ ‹  Tabs           ›       [Choose]  │ previous and next option
/// │    Option 1 of 3                     │
/// └──────────────────────────────────────┘
/// ```
///
/// It pages across the question's options that have a detail page, so the
/// person can compare them before picking. Choose on a single-choice question
/// closes the page and then answers as a tap on the row would
/// (`onChoose`); on a multi-choice question it toggles the option and stays.
@MainActor
final class AskOptionDetailViewController: UIViewController, RouterModalContainer {
    var onDismissed: (() -> Void)?

    private let question: AskQuestion
    /// The question's options that have a detail page, in order.
    private let pages: [AskOption]
    private var index: Int
    private let colors: ComposerThemeColors
    private let resourceAccess: MarkdownResourceAccess
    private let isSelected: (AskOption) -> Bool
    private let onChoose: (AskOption) -> Void
    /// A single choice waits until the page has closed, so the answer (which
    /// may send the Ask and close the sheet under it) runs on a settled stack.
    private var pendingChoice: AskOption?

    private var reader: FullScreenCodeViewController?
    private let readerSlot = UIView()
    private let bar = UIView()
    private let divider = UIView()
    private let titleLabel = UILabel()
    private let positionLabel = UILabel()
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
    /// chat's own readers. Nil when the option has no detail page.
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
        let pages = question.options.filter { $0.detailMarkdown != nil }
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
        detail.overrideUserInterfaceStyle = ThemeRuntimeState.currentThemeID().preferredColorScheme == .light
            ? .light
            : .dark
        AppHaptics.toolbarExpansion()
        Router.present(detail, presentation: .largeViewer(over: presenter.view), from: presenter)
        return detail
    }

    private var option: AskOption { pages[index] }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "ask.detail"
        view.backgroundColor = colors.bgDark
        buildBar()
        readerSlot.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(readerSlot)
        NSLayoutConstraint.activate([
            readerSlot.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            readerSlot.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            readerSlot.topAnchor.constraint(equalTo: view.topAnchor),
            readerSlot.bottomAnchor.constraint(equalTo: bar.topAnchor),
        ])
        showPage()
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
        bar.backgroundColor = colors.bgDark
        divider.backgroundColor = colors.comment.withAlphaComponent(0.2)

        titleLabel.font = UIFont.scaled(.headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 2
        titleLabel.textColor = colors.fg
        positionLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
        positionLabel.adjustsFontForContentSizeCategory = true
        positionLabel.textColor = colors.comment
        let labels = UIStackView(arrangedSubviews: [titleLabel, positionLabel])
        labels.axis = .vertical
        labels.spacing = 2
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        chooseButton.accessibilityIdentifier = "ask.detail.choose"
        chooseButton.setContentHuggingPriority(.required, for: .horizontal)
        chooseButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        chooseButton.addAction(UIAction { [weak self] _ in self?.choose() }, for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [previousButton, labels, nextButton, chooseButton])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12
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
            row.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -20),
            row.topAnchor.constraint(equalTo: bar.topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -10),
            chooseButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    /// Previous and next option sit beside the option's name, always in reach;
    /// the reader's own bar is full on a phone and would fold them into its menu.
    private func makePageButton(step: Int) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(
            systemName: step < 0 ? "chevron.left" : "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)
        )
        config.baseForegroundColor = colors.blue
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

    private func turnPage(_ step: Int) {
        let next = index + step
        guard pages.indices.contains(next) else { return }
        AppHaptics.selectionChanged()
        index = next
        showPage()
        UIAccessibility.post(notification: .screenChanged, argument: titleLabel)
    }

    /// The reader shows one body of text, so a new page is a new reader.
    private func showPage() {
        if let reader {
            reader.willMove(toParent: nil)
            reader.view.removeFromSuperview()
            reader.removeFromParent()
        }
        let reader = FullScreenCodeViewController(
            content: .markdown(
                content: option.detailMarkdown ?? "",
                filePath: nil,
                resourceAccess: resourceAccess
            )
        )
        self.reader = reader
        addChild(reader)
        reader.view.translatesAutoresizingMaskIntoConstraints = false
        readerSlot.addSubview(reader.view)
        NSLayoutConstraint.activate([
            reader.view.leadingAnchor.constraint(equalTo: readerSlot.leadingAnchor),
            reader.view.trailingAnchor.constraint(equalTo: readerSlot.trailingAnchor),
            reader.view.topAnchor.constraint(equalTo: readerSlot.topAnchor),
            reader.view.bottomAnchor.constraint(equalTo: readerSlot.bottomAnchor),
        ])
        reader.didMove(toParent: self)
        applyBar()
    }

    private func applyBar() {
        titleLabel.text = option.label
        positionLabel.text = pages.count > 1 ? "Option \(index + 1) of \(pages.count)" : nil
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
        let onBlue = ComposerColorContrast.foreground(for: colors.blue, fg: colors.fg, bg: colors.bg)
        var config = UIButton.Configuration.plain()
        config.title = title
        config.image = selected ? UIImage(systemName: "checkmark") : nil
        config.imagePadding = 6
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .small)
        config.baseForegroundColor = selected ? colors.blue : onBlue
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.scaled(.body, .semibold)
            return outgoing
        }
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20)
        config.background.backgroundColor = selected ? colors.blue.withAlphaComponent(0.16) : colors.blue
        config.background.cornerRadius = 12
        chooseButton.configuration = config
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
