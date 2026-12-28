import UIKit

/// The Files tab's one row, in place of a bar and a search bar: in the project's folder the search field, deeper the
/// path as pieces to tap and a search button, and View Options at the end. While somebody searches the row is the
/// field, with Cancel.
@MainActor
final class FilesPathRow: UIView, UITextFieldDelegate {
    struct Content: Equatable {
        /// The project's folder, then each folder down to the one on screen.
        var segments: [FileBrowserBreadcrumbCell.Segment] = []
        /// Whether the server's files can be searched.
        var searches = false
        /// Everywhere and the folder on screen, below the project's folder.
        var scopes: [String]?
        var scope = 0
    }

    /// A tap on the piece at this depth.
    var onOpen: (Int) -> Void = { _ in }
    var onTextChange: (String) -> Void = { _ in }
    var onScopeChange: (Int) -> Void = { _ in }
    /// The search began or ended, by the person or by `endSearch`.
    var onSearchingChange: () -> Void = {}

    private(set) var isSearching = false
    private var content = Content()
    private var themeID: ThemeID?

    private let field = UISearchTextField()
    private let scopeButton = UIButton(configuration: .plain())
    private let path = UIScrollView()
    private let pathFade = CAGradientLayer()
    private let pieces = UIStackView()
    private let searchButton = UIButton(configuration: .plain())
    private let sortButton = UIButton(configuration: .plain())
    private let cancelButton = UIButton(configuration: .plain())
    private let stack = UIStackView()
    private var needsScrollToEnd = false
    private var scrolledWidth: CGFloat = 0

    static let height: CGFloat = 44

    /// `viewOptions` is the browser's own item: its menu and what it says.
    init(viewOptions: UIBarButtonItem) {
        super.init(frame: .zero)
        accessibilityIdentifier = "fileBrowser.row"
        buildField()
        buildPath()
        for (button, image, label, identifier) in [
            (searchButton, UIImage.icon(.actionSearch), String(localized: "Search files"), "fileBrowser.search.begin"),
            (sortButton, viewOptions.image, viewOptions.title, viewOptions.accessibilityIdentifier),
        ] {
            button.configuration?.image = image
            button.configuration?.contentInsets = .zero
            button.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline)
            button.accessibilityLabel = label
            button.accessibilityIdentifier = identifier
            button.toolTip = label
            button.maximumContentSizeCategory = .accessibilityMedium
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
        }
        searchButton.addAction(UIAction { [weak self] _ in self?.beginSearch() }, for: .primaryActionTriggered)
        sortButton.menu = viewOptions.menu
        sortButton.showsMenuAsPrimaryAction = true
        cancelButton.configuration?.title = String(localized: "Cancel")
        cancelButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6)
        cancelButton.accessibilityIdentifier = "fileBrowser.search.cancel"
        cancelButton.addAction(UIAction { [weak self] _ in self?.endSearch() }, for: .primaryActionTriggered)
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)

        for view in [field, path, searchButton, cancelButton, sortButton] { stack.addArrangedSubview(view) }
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // The row's one height follows large text (the field's, the path's).
        let height = stack.heightAnchor.constraint(equalToConstant: Self.height)
        height.priority = .defaultLow
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            stack.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.height),
            height,
        ])
        arrange()
        // The names are drawn for one text size.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            guard let palette = self.themeID?.palette else { return }
            self.needsScrollToEnd = true
            self.drawPieces(palette)
            self.drawScope(palette)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Content

    func show(_ next: Content, text: String, themeID theme: ThemeID) {
        if (field.text ?? "") != text { field.text = text }
        guard next != content || theme != themeID else { return }
        let old = content
        let palette = theme.palette
        content = next
        themeID = theme
        // Another folder, or one the server can't search: what was searched is gone with it.
        if !next.searches, isSearching { endSearch() }
        if next.segments != old.segments { needsScrollToEnd = true }
        drawPieces(palette)
        drawScope(palette)
        for button in [searchButton, sortButton] { button.tintColor = palette.ui.fg }
        cancelButton.tintColor = palette.ui.blue
        field.textColor = palette.ui.fg
        field.attributedPlaceholder = NSAttributedString(
            string: String(localized: "Search files"), attributes: [.foregroundColor: palette.ui.comment]
        )
        field.leftView?.tintColor = palette.ui.comment
        arrange()
    }

    /// The field takes the row and the cursor.
    func beginSearch() {
        guard content.searches else { return }
        setSearching(true)
        field.becomeFirstResponder()
    }

    /// As Cancel does: the text goes, the row is back.
    func endSearch() {
        field.text = ""
        field.resignFirstResponder()
        onTextChange("")
        setSearching(false)
    }

    private func setSearching(_ searching: Bool) {
        guard searching != isSearching else { return }
        isSearching = searching
        arrange()
        onSearchingChange()
    }

    private var isDeep: Bool { content.segments.count > 1 }

    /// Which of the row's parts stand in it now.
    private func arrange() {
        let showsField = content.searches && (isSearching || !isDeep)
        let hidden: [(UIView, Bool)] = [
            (field, !showsField), (path, showsField), (searchButton, showsField || !content.searches),
            (cancelButton, !isSearching), (sortButton, isSearching),
        ]
        for (view, hides) in hidden where view.isHidden != hides { view.isHidden = hides }
    }

    // MARK: Search

    private func buildField() {
        field.delegate = self
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.returnKeyType = .search
        field.accessibilityIdentifier = "fileBrowser.search"
        field.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            onTextChange(field.text ?? "")
        }, for: .editingChanged)
        scopeButton.accessibilityIdentifier = "fileBrowser.searchScope"
        scopeButton.accessibilityLabel = String(localized: "Search In")
        scopeButton.showsMenuAsPrimaryAction = true
        scopeButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 4)
        scopeButton.configuration?.indicator = .popup
        scopeButton.configuration?.titleLineBreakMode = .byTruncatingMiddle
    }

    /// Below the project's folder the field's own picture says where it searches, and changes it.
    private func drawScope(_ palette: ThemePalette) {
        guard let scopes = content.scopes, scopes.indices.contains(content.scope) else {
            if field.leftView === scopeButton { field.leftView = UIImageView(image: .icon(.actionSearch)) }
            return
        }
        // In very large text the name would leave the field no room for what is typed.
        let showsName = !traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        var title = AttributedString(scopes[content.scope])
        title.font = FileBrowserBreadcrumbCell.font(.subheadline, .medium)
        scopeButton.configuration?.attributedTitle = showsName ? title : nil
        scopeButton.configuration?.image = showsName ? nil : .icon(.actionSearch)
        scopeButton.configuration?.baseForegroundColor = palette.ui.fgDim
        scopeButton.accessibilityValue = scopes[content.scope]
        scopeButton.menu = UIMenu(options: .singleSelection, children: scopes.enumerated().map { index, name in
            UIAction(title: name, state: index == content.scope ? .on : .off) { [weak self] _ in self?.onScopeChange(index) }
        })
        // A long folder name leaves the field most of its width.
        let width = min(scopeButton.intrinsicContentSize.width, 130)
        scopeButton.frame = CGRect(x: 0, y: 0, width: width, height: 36)
        if field.leftView !== scopeButton { field.leftView = scopeButton }
        field.leftViewMode = .always
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        setSearching(true)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    // MARK: Path

    private func buildPath() {
        path.showsHorizontalScrollIndicator = false
        path.alwaysBounceHorizontal = false
        path.accessibilityIdentifier = "fileBrowser.path"
        path.delegate = self
        pieces.alignment = .fill
        pieces.translatesAutoresizingMaskIntoConstraints = false
        path.addSubview(pieces)
        NSLayoutConstraint.activate([
            pieces.leadingAnchor.constraint(equalTo: path.contentLayoutGuide.leadingAnchor),
            pieces.trailingAnchor.constraint(equalTo: path.contentLayoutGuide.trailingAnchor),
            pieces.topAnchor.constraint(equalTo: path.contentLayoutGuide.topAnchor),
            pieces.bottomAnchor.constraint(equalTo: path.contentLayoutGuide.bottomAnchor),
            pieces.heightAnchor.constraint(equalTo: path.frameLayoutGuide.heightAnchor),
        ])
        pathFade.startPoint = CGPoint(x: 0, y: 0.5)
        pathFade.endPoint = CGPoint(x: 1, y: 0.5)
        pathFade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor]
    }

    private func drawPieces(_ palette: ThemePalette) {
        for view in pieces.arrangedSubviews { view.removeFromSuperview() }
        let current = content.segments.last?.depth
        for (index, segment) in content.segments.enumerated() {
            if index > 0 {
                let chevron = FileBrowserBreadcrumbCell.makeChevron()
                chevron.tintColor = palette.ui.comment.withAlphaComponent(0.6)
                chevron.setContentHuggingPriority(.required, for: .horizontal)
                chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
                pieces.addArrangedSubview(chevron)
            }
            pieces.addArrangedSubview(piece(segment, isCurrent: segment.depth == current, palette: palette))
        }
    }

    private func piece(_ segment: FileBrowserBreadcrumbCell.Segment, isCurrent: Bool, palette: ThemePalette) -> UIView {
        var configuration = UIButton.Configuration.plain()
        var title = AttributedString(segment.label)
        title.font = FileBrowserBreadcrumbCell.font(.subheadline, isCurrent ? .semibold : .regular)
        title.foregroundColor = isCurrent ? palette.ui.fg : palette.ui.comment
        configuration.attributedTitle = title
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 11, leading: 6, bottom: 11, trailing: 6)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            if !isCurrent { self?.onOpen(segment.depth) }
        })
        // Each piece its name's width; the scroll view takes what is too long for the row.
        button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.accessibilityLabel = String(localized: "Path, \(segment.label)")
        button.accessibilityIdentifier = "fileBrowser.path.\(segment.depth)"
        button.accessibilityTraits = isCurrent ? [.button, .selected] : .button
        return button
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        stack.layoutIfNeeded()
        // The folder on screen, at the end, stays in view, also as the row gets narrower.
        guard !path.isHidden, needsScrollToEnd || path.bounds.width != scrolledWidth, path.bounds.width > 0 else { return }
        needsScrollToEnd = false
        scrolledWidth = path.bounds.width
        path.contentOffset.x = max(0, path.contentSize.width - path.bounds.width)
        fadePath()
    }

    /// Pieces scrolled off fade out at the edge instead of being cut.
    private func fadePath() {
        let isCut = path.contentOffset.x > 1
        if (path.layer.mask != nil) != isCut { path.layer.mask = isCut ? pathFade : nil }
        guard isCut, path.bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pathFade.frame = path.bounds
        pathFade.locations = [0, NSNumber(value: Double(20 / path.bounds.width))]
        CATransaction.commit()
    }
}

extension FilesPathRow: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) { fadePath() }
}
