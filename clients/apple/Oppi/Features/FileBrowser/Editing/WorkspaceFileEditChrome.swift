import UIKit

/// Spoken save-state words and toolbar glyphs for the editor.
enum WorkspaceFileEditStatusPresentation {
    /// Shape-only mapping. Warning is the triangle, not a tint.
    enum Indicator: Equatable, Sendable {
        case symbol(String)
        case progress
    }

    /// `createsFile` says nothing is on disk yet, so a clean buffer has not been
    /// saved anywhere: the editor says so instead of claiming a saved file.
    static func label(for status: WorkspaceFileEditSession.Status, createsFile: Bool = false) -> String {
        switch status {
        case .saved where createsFile: String(localized: "New")
        case .saved: String(localized: "Saved")
        case .pending: String(localized: "Edited")
        case .saving: String(localized: "Saving…")
        case .offline: String(localized: "Offline")
        case .verifying: String(localized: "Checking…")
        case .conflict: String(localized: "Conflict")
        case .deleted: String(localized: "Deleted")
        case .tooLarge: String(localized: "Too Large")
        case .failed: String(localized: "Not Saved")
        }
    }

    static func indicator(for status: WorkspaceFileEditSession.Status) -> Indicator {
        switch status {
        case .saved: .symbol("checkmark.circle")
        case .pending: .symbol("pencil.circle")
        case .saving, .verifying: .progress
        case .offline: .symbol("wifi.slash")
        case .conflict, .deleted, .tooLarge, .failed: .symbol("exclamationmark.triangle")
        }
    }

    /// Banner lines. "Kept on this device" is claimed only while the last
    /// protected-draft write succeeded.
    static func bannerLines(
        status: WorkspaceFileEditSession.Status,
        maxBytes: Int,
        draftPersistenceError: String?,
        draftNotice: String?,
        recovered: Bool
    ) -> [String] {
        let kept = draftPersistenceError == nil
            ? " " + String(localized: "Your edits are kept on this device.")
            : ""
        var lines: [String] = []
        switch status {
        case .conflict:
            lines.append(String(localized: "This file changed on the server. Saving is paused.") + kept)
        case .deleted:
            lines.append(String(localized: "This file is gone from the server and will not be recreated.") + kept)
        case .tooLarge:
            lines.append(String(localized: "Too large to save. The limit is \(SessionFormatting.byteCount(maxBytes)).") + kept)
        case .failed(let message):
            lines.append(String(localized: "Not saved: \(message)") + kept)
        case .offline:
            lines.append(String(localized: "Can't reach the server. Saving will retry.") + kept)
        case .pending where recovered && draftPersistenceError == nil:
            lines.append(String(localized: "Recovered unsaved edits."))
        case .saved, .pending, .saving, .verifying:
            break
        }
        if let draftPersistenceError {
            lines.append(String(
                localized: "Your edits could not be stored on this device (\(draftPersistenceError)). They exist only in this editor until the server saves them."
            ))
        }
        if let draftNotice { lines.append(draftNotice) }
        return lines
    }

    /// What a reader says while the document has edits the server does not hold;
    /// nil when it holds them all, or a save is under way. `showsEdits`: the
    /// reader shows those edits rather than the server's version.
    static func readerNote(
        status: WorkspaceFileEditSession.Status,
        maxBytes: Int,
        isKept: Bool,
        showsEdits: Bool
    ) -> String? {
        var parts: [String]
        switch status {
        case .saved, .saving: return nil
        case .pending: parts = [String(localized: "Not saved.")]
        case .offline: parts = [String(localized: "Not saved yet: can't reach the server. Saving will retry.")]
        case .verifying: parts = [String(localized: "Not saved yet: checking whether your edits reached the server.")]
        case .conflict: parts = [String(localized: "Not saved: this file changed on the server.")]
        case .deleted: parts = [String(localized: "Not saved: this file is gone from the server.")]
        case .tooLarge:
            parts = [String(localized: "Not saved: too large. The limit is \(SessionFormatting.byteCount(maxBytes)).")]
        case .failed(let message): parts = [String(localized: "Not saved: \(message)")]
        }
        if !isKept {
            parts.append(String(localized: "Your edits could not be stored on this device. Closing Oppi loses them."))
        } else if showsEdits {
            parts.append(String(localized: "This text is only on this device."))
        } else {
            parts.append(String(localized: "Your edits are kept on this device."))
        }
        parts.append(String(localized: "Tap to edit or review."))
        return parts.joined(separator: " ")
    }

    static func offersConflictActions(_ status: WorkspaceFileEditSession.Status) -> Bool {
        switch status {
        case .conflict, .deleted, .failed: true
        default: false
        }
    }
}

/// Draws the locked SF Symbol as pixels. A live `UIImageView` in a bar item
/// keeps checkmark.circle's Select trait.
private final class WorkspaceFileEditStatusSymbolCanvas: UIView {
    var systemName = "" {
        didSet {
            if oldValue != systemName { redrawSymbol() }
        }
    }

    private var symbolImage: UIImage?
    nonisolated(unsafe) private var themeObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        // `WorkspaceFileEditStatusView` speaks the status.
        isAccessibilityElement = false
        // "queue: .main" so a theme change posted from any thread runs this
        // view's main-actor work on the main thread instead of trapping.
        themeObserver = NotificationCenter.default.addObserver(
            forName: .oppiThemeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.themeDidChange() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    override var intrinsicContentSize: CGSize { CGSize(width: 22, height: 22) }

    override func draw(_ rect: CGRect) {
        symbolImage?.draw(in: rect)
    }

    /// The palette's comment color is a snapshot. UIKit toolbar glyphs are not
    /// recreated when the palette changes, so redraw from the live palette.
    private func themeDidChange() {
        redrawSymbol()
    }

    private func redrawSymbol() {
        symbolImage = Self.drawnSymbol(systemName)
        setNeedsDisplay()
    }

    private static func drawnSymbol(_ name: String) -> UIImage? {
        guard !name.isEmpty else { return nil }
        let config = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)
        guard let symbol = UIImage(systemName: name, withConfiguration: config) else { return nil }
        let tinted = symbol.withTintColor(ThemeRuntimeState.currentPalette().comment, renderingMode: .alwaysOriginal)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: tinted.size, format: format).image { _ in
            tinted.draw(at: .zero)
        }
    }
}

/// The editor's status banner: what went wrong with the save and, for a
/// conflict or a failure, Review Changes and Use Disk Version. Hidden while
/// there is nothing to say. The owner calls `update(palette:)` from its
/// `updateProperties()`, which reads the session's `@Observable` state.
@MainActor
final class WorkspaceFileEditBannerView: UIView {
    private let session: WorkspaceFileEditSession
    private let label = UILabel()
    private let reviewButton: UIButton
    private let useDiskButton: UIButton
    private let actions: WorkspaceFileEditActionRow

    init(session: WorkspaceFileEditSession, onReview: @escaping () -> Void, onUseDisk: @escaping () -> Void) {
        self.session = session
        reviewButton = WorkspaceFileEditButtons.bordered(String(localized: "Review Changes"), action: onReview)
        reviewButton.accessibilityIdentifier = "workspace-file-editor.review"
        useDiskButton = WorkspaceFileEditButtons.bordered(String(localized: "Use Disk Version"), action: onUseDisk)
        useDiskButton.accessibilityIdentifier = "workspace-file-editor.use-disk"
        actions = WorkspaceFileEditActionRow(keep: reviewButton, discard: useDiskButton, style: .footnote, spreads: false)
        super.init(frame: .zero)
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.accessibilityIdentifier = "workspace-file-editor.banner"
        let column = UIStackView(arrangedSubviews: [label, actions])
        column.axis = .vertical
        // Full width, so the actions know what room their titles have.
        column.alignment = .fill
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
        update(palette: ThemeRuntimeState.currentPalette())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The session's state is observable, so the banner follows it on its own:
    /// a page a reader presented hears of nothing else while it is open.
    override func updateProperties() {
        super.updateProperties()
        update(palette: ThemeRuntimeState.currentPalette())
    }

    func update(palette: ThemePalette) {
        let lines = WorkspaceFileEditStatusPresentation.bannerLines(
            status: session.status,
            maxBytes: session.maxBytes,
            draftPersistenceError: session.draftPersistenceError,
            draftNotice: session.draftNotice,
            recovered: session.recoveredDraft
        )
        isHidden = lines.isEmpty
        label.text = lines.joined(separator: "\n")
        label.textColor = palette.ui.fg
        actions.isHidden = !WorkspaceFileEditStatusPresentation.offersConflictActions(session.status)
        backgroundColor = palette.ui.bgHighlight
        // Hosted SwiftUI buttons took the root's `.themeBlue` tint.
        tintColor = palette.ui.blue
    }
}

/// SwiftUI `.bordered` and `.borderedProminent` capsules in the tint color,
/// for the banner and the conflict review. (SwiftUI drew the Use Disk
/// Version buttons' destructive role in the tint as well.)
@MainActor
enum WorkspaceFileEditButtons {
    static func bordered(
        _ title: String,
        prominent: Bool = false,
        action: @escaping () -> Void
    ) -> UIButton {
        var configuration: UIButton.Configuration = prominent ? .borderedProminent() : .tinted()
        configuration.cornerStyle = .capsule
        configuration.title = title
        // A title wider than the screen wraps; it never shortens to "…".
        configuration.titleLineBreakMode = .byWordWrapping
        configuration.titleAlignment = .center
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }
}

/// A refused save's two answers, the one that keeps the person's text first.
/// Side by side while both titles fit whole, else one above the other: a row
/// that shortens a title can hide the one that keeps the text.
@MainActor
final class WorkspaceFileEditActionRow: UIStackView {
    private let buttons: [UIButton]
    private let style: UIFont.TextStyle
    private let gap = UIView()
    private var titleFont: UIFont?

    /// `spreads` puts the two at the row's ends rather than beside each other.
    init(keep: UIButton, discard: UIButton, style: UIFont.TextStyle, spreads: Bool) {
        buttons = [keep, discard]
        self.style = style
        super.init(frame: .zero)
        gap.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        for view in spreads ? [keep, gap, discard] : [keep, discard, gap] { addArrangedSubview(view) }
        spacing = 12
        alignment = .center
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The text size is a trait, so a change of it runs this again.
    override func updateProperties() {
        super.updateProperties()
        let size = UIFont.preferredFont(
            forTextStyle: style,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)
        ).pointSize
        let font = UIFontMetrics(forTextStyle: style)
            .scaledFont(for: .systemFont(ofSize: size, weight: .semibold), compatibleWith: traitCollection)
        guard font.pointSize != titleFont?.pointSize else { return }
        titleFont = font
        for button in buttons {
            button.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = font
                return outgoing
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        arrange()
        super.layoutSubviews()
    }

    /// Measures the titles on one line, whatever the arrangement is now, so the
    /// answer depends on the width and the text size alone.
    private func arrange() {
        guard bounds.width > 0, let titleFont else { return }
        let needed = buttons.filter { !$0.isHidden }.reduce(spacing) { width, button in
            guard let configuration = button.configuration else { return width }
            let title = ((configuration.title ?? "") as NSString).size(withAttributes: [.font: titleFont]).width
            let insets = configuration.contentInsets
            return width + ceil(title) + max(insets.leading + insets.trailing, 24) + spacing
        }
        let stacks = needed > bounds.width
        guard stacks != (axis == .vertical) else { return }
        axis = stacks ? .vertical : .horizontal
        alignment = stacks ? .fill : .center
        gap.isHidden = stacks
    }
}

/// Disk version against the draft, in a sheet with a bar. Replace uses the
/// tag of exactly this read.
@MainActor
final class WorkspaceFileConflictReviewViewController: UIViewController {
    private enum Phase {
        case loading
        case diff(FullScreenCodeContent)
        case resolved
        case unavailable
    }

    private let session: WorkspaceFileEditSession
    private let filePath: String
    private let reviewCommentSelectionScope: ReviewCommentSelectionScope?
    private var phase: Phase = .loading {
        didSet { mountContent() }
    }
    private var loadTask: Task<Void, Never>?
    private let contentView = UIView()
    private let actionsBar = UIView()
    private var replaceButton: UIButton?
    private weak var reader: FullScreenCodeViewController?

    init(
        session: WorkspaceFileEditSession,
        filePath: String,
        reviewCommentSelectionScope: ReviewCommentSelectionScope?,
        onUseDisk: @escaping () -> Void,
        onReplace: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.session = session
        self.filePath = filePath
        self.reviewCommentSelectionScope = reviewCommentSelectionScope
        super.init(nibName: nil, bundle: nil)
        title = String(localized: "Review Changes")
        navigationItem.largeTitleDisplayMode = .never
        let close = UIBarButtonItem(
            title: String(localized: "Keep Editing"),
            image: UIImage(systemName: "pencil"),
            primaryAction: UIAction { _ in onClose() }
        )
        close.accessibilityIdentifier = "workspace-file-review.close"
        navigationItem.leftBarButtonItem = close
        let useDisk = WorkspaceFileEditButtons.bordered(String(localized: "Use Disk Version"), action: onUseDisk)
        useDisk.accessibilityIdentifier = "workspace-file-review.use-disk"
        let replace = WorkspaceFileEditButtons.bordered(
            String(localized: "Replace Disk Version"),
            prominent: true,
            action: onReplace
        )
        replace.accessibilityIdentifier = "workspace-file-review.replace"
        replaceButton = replace
        let row = WorkspaceFileEditActionRow(keep: replace, discard: useDisk, style: .subheadline, spreads: true)
        row.translatesAutoresizingMaskIntoConstraints = false
        actionsBar.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: actionsBar.topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: actionsBar.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            row.leadingAnchor.constraint(equalTo: actionsBar.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: actionsBar.safeAreaLayoutGuide.trailingAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        for subview in [contentView, actionsBar] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        // The actions stay visible above the diff; their fill runs to the
        // bottom edge.
        NSLayoutConstraint.activate([
            contentView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            contentView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentView.bottomAnchor.constraint(equalTo: actionsBar.topAnchor),
            actionsBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            actionsBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            actionsBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        mountContent()
        loadTask = Task { [weak self] in await self?.load() }
    }

    deinit {
        loadTask?.cancel()
    }

    override func updateProperties() {
        super.updateProperties()
        let themeID = AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()
        // The hosted screen's page background, under the bar.
        view.backgroundColor = themeID.palette.ui.bg
        actionsBar.backgroundColor = themeID.palette.ui.bgHighlight
        // Hosted SwiftUI buttons and bar items took the root's `.themeBlue` tint.
        view.tintColor = themeID.palette.ui.blue
        navigationItem.leftBarButtonItem?.tintColor = themeID.palette.ui.blue
        reader?.applyThemeIfNeeded(themeID)
        replaceButton?.isHidden = !(session.status == .conflict && session.reviewedDisk?.etag != nil)
    }

    private func mountContent() {
        guard isViewLoaded else { return }
        for child in children {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        contentView.subviews.forEach { $0.removeFromSuperview() }
        let content: UIView
        switch phase {
        case .loading:
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            spinner.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            ])
            return
        case .diff(let diff):
            let reader = FullScreenCodeViewController(
                content: diff,
                presentationMode: .contentOnly(),
                reviewCommentSelectionContext: reviewCommentSelectionScope?.makeContext()
            )
            addChild(reader)
            pin(reader.view)
            reader.didMove(toParent: self)
            self.reader = reader
            return
        case .resolved:
            content = ReviewPagePlaceholder.show(.empty(
                title: String(localized: "Already Saved"),
                systemImage: "checkmark.circle",
                message: String(localized: "The disk version matches your edits.")
            ))
        case .unavailable:
            content = ReviewPagePlaceholder.unavailable(
                title: String(localized: "Unable to Load"),
                message: String(localized: "The disk version could not be read. Your edits were not changed.")
            )
        }
        pin(content)
    }

    private func pin(_ content: UIView) {
        content.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: contentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    private func load() async {
        let outcome = await session.reviewDisk()
        guard !Task.isCancelled else { return }
        let draft = session.currentText
        switch outcome {
        case .snapshot(let snapshot):
            if session.status == .saved {
                phase = .resolved
                return
            }
            let disk = WorkspaceFileTextCodec.decode(snapshot.bytes) ?? ""
            phase = .diff(Self.diffContent(disk: disk, draft: draft, filePath: filePath))
        case .missing, .creatable:
            // No disk version: the draft is compared with nothing.
            phase = .diff(Self.diffContent(disk: "", draft: draft, filePath: filePath))
        case .failed:
            phase = .unavailable
        }
    }

    static func diffContent(disk: String, draft: String, filePath: String) -> FullScreenCodeContent {
        let lines = DiffEngine.compute(old: disk, new: draft)
        return .diff(ToolDiffDocument(
            lines: lines,
            filePath: filePath,
            copyText: DiffEngine.formatUnified(lines)
        ))
    }
}

// MARK: - Bar items (UIKit)

/// Bar items while a file is being edited: save status, Editor Options,
/// Source/Preview, Done. Every item carries a title and a symbol so the Duo
/// vertical rail can show it; the horizontal bar renders them icon-only.
@MainActor
final class WorkspaceFileEditBarItems {
    private let statusView = WorkspaceFileEditStatusView()
    private lazy var statusItem = UIBarButtonItem(customView: statusView)
    /// The same status as a symbol, for a `UINavigationItem`: a navigation bar
    /// lays a custom-view item out in an endless loop, so the page a reader
    /// hosts in a stack of its own shows this instead of `statusItem`.
    private lazy var statusImageItem = UIBarButtonItem(image: nil, style: .plain, target: nil, action: nil)
    /// Keeps the passive status glyph out of the buttons' glass group.
    private let spacer = UIBarButtonItem.fixedSpace()
    private let optionsItem: UIBarButtonItem
    private let previewItem: UIBarButtonItem
    private let doneItem: UIBarButtonItem

    /// The open file's wrap kind, read when the options menu opens: the viewer
    /// keeps one of these across file switches, so it cannot capture the kind.
    private let wrapKind: @MainActor () -> CodeEditorWrapKind

    /// The options menu's rows as they would open now. `preferences` lets a
    /// test use its own.
    func optionsElements(preferences: CodeEditorPreferences = .shared) -> [UIMenuElement] {
        WorkspaceFileEditorOptions.elements(preferences, wrapKind: wrapKind())
    }

    init(wrapKind: @escaping @MainActor () -> CodeEditorWrapKind, onTogglePreview: @escaping @MainActor () -> Void, onDone: @escaping @MainActor () -> Void) {
        self.wrapKind = wrapKind
        optionsItem = UIBarButtonItem(
            title: String(localized: "Editor Options"),
            image: UIImage(systemName: "slider.horizontal.3"),
            menu: WorkspaceFileEditorOptions.menu(wrapKind: wrapKind)
        )
        optionsItem.accessibilityIdentifier = "workspace-file-editor.options"
        previewItem = UIBarButtonItem(primaryAction: UIAction { _ in onTogglePreview() })
        previewItem.accessibilityIdentifier = "workspace-file-editor.preview-toggle"
        doneItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in onDone() })
        doneItem.style = .prominent
        doneItem.accessibilityIdentifier = "workspace-file-editor.done"
        update(status: .saved, isShowingPreview: false)
    }

    /// `rightBarButtonItems` order: Done is the trailing-most.
    var items: [UIBarButtonItem] {
        [doneItem, previewItem, optionsItem, spacer, statusItem]
    }

    /// The bar's Done, for a sheet that points at it on iPad.
    var done: UIBarButtonItem { doneItem }

    /// The same controls for a `UINavigationItem`, where the status is a symbol
    /// rather than the live status view.
    var navigationItems: [UIBarButtonItem] {
        [doneItem, previewItem, optionsItem, statusImageItem]
    }

    func update(
        status: WorkspaceFileEditSession.Status,
        isShowingPreview: Bool,
        createsFile: Bool = false
    ) {
        statusView.status = status
        statusView.createsFile = createsFile
        switch WorkspaceFileEditStatusPresentation.indicator(for: status) {
        case .symbol(let name):
            statusImageItem.image = UIImage(systemName: name)
        case .progress:
            statusImageItem.image = UIImage(systemName: "arrow.triangle.2.circlepath")
        }
        statusImageItem.accessibilityLabel = WorkspaceFileEditStatusPresentation.label(
            for: status,
            createsFile: createsFile
        )
        let title = isShowingPreview ? String(localized: "Source") : String(localized: "Preview")
        if previewItem.title != title {
            previewItem.title = title
            previewItem.image = UIImage(systemName: isShowingPreview ? "doc.text" : "eye")
        }
    }
}

/// Quick editor settings while editing; the same values as Settings > Editor.
/// Built each time it opens, so it shows the current values.
@MainActor
enum WorkspaceFileEditorOptions {
    /// `wrapKind` is the open file's, read when the menu opens: Wrap Lines in
    /// the menu changes that kind's setting, as Settings > Editor does.
    static func menu(wrapKind: @escaping @MainActor () -> CodeEditorWrapKind, preferences: CodeEditorPreferences = .shared) -> UIMenu {
        UIMenu(children: [
            UIDeferredMenuElement.uncached { completion in
                completion(elements(preferences, wrapKind: wrapKind()))
            },
        ])
    }

    static func elements(_ preferences: CodeEditorPreferences, wrapKind: CodeEditorWrapKind) -> [UIMenuElement] {
        let keybindings = UIMenu(
            title: String(localized: "Keybindings"),
            options: [.displayInline, .singleSelection],
            children: CodeEditorKeybindings.allCases.map { keybindings in
                UIAction(
                    title: keybindings.label,
                    state: preferences.keybindings == keybindings ? .on : .off
                ) { _ in preferences.keybindings = keybindings }
            }
        )
        let toggles: [(String, Bool, (Bool) -> Void)] = [
            (String(localized: "Auto-Save"), preferences.autoSaves, { preferences.autoSaves = $0 }),
            (String(localized: "Syntax Highlighting"), preferences.highlightsSyntax, { preferences.highlightsSyntax = $0 }),
            (String(localized: "Line Numbers"), preferences.showsLineNumbers, { preferences.showsLineNumbers = $0 }),
            (String(localized: "Wrap Lines"), preferences.wrapsLines(for: wrapKind), { preferences.setWrapsLines($0, for: wrapKind) }),
            (String(localized: "Keyboard Bar"), preferences.showsKeyBar, { preferences.showsKeyBar = $0 }),
        ]
        let settings = UIMenu(options: .displayInline, children: toggles.map { title, isOn, set in
            UIAction(title: title, state: isOn ? .on : .off) { _ in set(!isOn) }
        })
        return [keybindings, settings]
    }
}

/// The editing bar's passive save-status glyph: the drawn symbol, or a small
/// spinner while saving or checking. VoiceOver speaks `label(for:)`.
final class WorkspaceFileEditStatusView: UIView {
    var status: WorkspaceFileEditSession.Status = .saved {
        didSet { apply() }
    }

    /// Nothing is on disk yet: a clean buffer means "not created", not "saved".
    var createsFile = false {
        didSet { apply() }
    }

    private let canvas = WorkspaceFileEditStatusSymbolCanvas()
    private let spinner = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityIdentifier = "workspace-file-editor.status"
        accessibilityTraits = []
        for subview in [canvas, spinner] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
            NSLayoutConstraint.activate([
                subview.centerXAnchor.constraint(equalTo: centerXAnchor),
                subview.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
        // Keeps Saving/Checking from resizing Preview and Done.
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.slot),
            heightAnchor.constraint(equalToConstant: Self.slot),
            canvas.widthAnchor.constraint(equalToConstant: Self.slot),
            canvas.heightAnchor.constraint(equalToConstant: Self.slot),
        ])
        spinner.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize { CGSize(width: Self.slot, height: Self.slot) }

    private static let slot: CGFloat = 22

    private func apply() {
        accessibilityLabel = WorkspaceFileEditStatusPresentation.label(
            for: status,
            createsFile: createsFile
        )
        switch WorkspaceFileEditStatusPresentation.indicator(for: status) {
        case .progress:
            canvas.isHidden = true
            spinner.color = ThemeRuntimeState.currentPalette().comment
            spinner.startAnimating()
        case .symbol(let name):
            spinner.stopAnimating()
            canvas.systemName = name
            canvas.isHidden = false
        }
    }
}
