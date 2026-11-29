import UIKit

/// Prompt Texts: the texts Oppi adds to a session's prompt on one server (the Mobile Output
/// Guide, the docs hint, the CLI hint), each as sessions get it now. A text is Oppi's default
/// until the owner edits it: its reader's pencil opens Oppi's own file for it in the server's data
/// directory (`origin=oppi`), seeded with the default, so the first real edit creates the file.
/// Reset deletes the file, and sessions get Oppi's default again. Whether a text is added at all
/// stays its switch's, on Server Settings.
@MainActor
final class OppiPromptTextsViewController: ListScreenController<
    OppiPromptTextsViewController.Section, OppiPromptTextsViewController.Item
> {
    enum Section: Hashable, Sendable {
        case status
        case text(String)
    }

    enum Item: Hashable, Sendable {
        case text(String)
        case reset(String)
    }

    private let root: AppRootEnvironment
    /// The server's connection, as Server Settings has it for the server it is pinned to.
    private let connection: ServerConnection?
    private let review = RouterModalPresenter()
    private var texts: [OppiPromptText] = [] {
        didSet { setNeedsUpdateProperties() }
    }
    /// The text whose reader is open, by name.
    private var reviewing: String? {
        didSet { setNeedsUpdateProperties() }
    }
    private var resetError: String?

    init(root: AppRootEnvironment, connection: ServerConnection?) {
        self.root = root
        self.connection = connection
        super.init(
            title: String(localized: "Prompt Texts"),
            listIdentifier: "server.promptTexts.list",
            headers: true,
            footers: true
        )
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }

    override func viewDidLoad() {
        super.viewDidLoad()
        review.anchor = self
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        review.sync()
    }

    override var loadPolicy: LoadPolicy { .onceUntilSubjectChanges }
    override func loadConnection() -> ServerConnection? { connection }

    override func load() async throws {
        let api = try requireAPIClient()
        let loaded = try await api.getOppiPromptTexts().texts
        guard !Task.isCancelled else { return }
        texts = loaded
    }

    override func loadingCaption() -> String? { String(localized: "Loading prompt texts…") }
    override func failureTitle() -> String? { String(localized: "Couldn't Load Prompt Texts") }

    override func updateProperties() {
        super.updateProperties()
        updateReview()
        errorAlerts.sync(title: String(localized: "Prompt Texts"), message: resetError) { [weak self] shown in
            if self?.resetError == shown { self?.resetError = nil }
        }
    }

    // MARK: - List

    override func sections() -> [ListSection<Section, Item>] {
        [ListSection(.status, items: [])] + texts.map { text in
            ListSection(
                .text(text.name),
                header: Self.title(of: text.name),
                footer: Self.footer(of: text),
                items: [.text(text.name)] + (text.source == .file ? [.reset(text.name)] : [])
            )
        }
    }

    override func stateSection() -> Section? { .status }
    override var animatesUpdates: Bool { false }
    override var rowStyle: ListRowStyle { .card }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .text(let name):
            let text = texts.first { $0.name == name }
            return AnyHashable([AnyHashable(text?.content), AnyHashable(text?.source == .file)])
        case .reset:
            return super.inputs(of: item)
        }
    }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        switch item {
        case .text(let name):
            guard let text = texts.first(where: { $0.name == name }) else { return }
            let customized = text.source == .file
            ListScreen.buttonRow(
                cell,
                identifier: "server.promptTexts.\(name)",
                label: Self.title(of: name),
                value: customized ? String(localized: "Customized") : String(localized: "Oppi default")
            ) { [weak self] in
                self?.reviewing = name
            }
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.stack([
                    ControlRowViews.label(text.content, style: .body, color: palette.ui.fg, lines: 8),
                    ControlRowViews.label(
                        customized ? String(localized: "Customized: \(text.path)") : String(localized: "Oppi's default"),
                        style: .caption1,
                        color: palette.ui.comment
                    ),
                ], spacing: 10, alignment: .leading)
            }
        case .reset(let name):
            ListScreen.buttonRow(
                cell,
                identifier: "server.promptTexts.\(name).reset",
                label: String(localized: "Reset to Oppi's Default")
            ) { [weak self] in
                self?.reset(name)
            }
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.label(
                    String(localized: "Reset to Oppi's Default"),
                    style: .body,
                    color: palette.ui.red
                )
            }
        }
    }

    // MARK: - Actions

    private func reset(_ name: String) {
        Task { [weak self] in
            guard let self, let api = connection?.apiClient else { return }
            do {
                let text = try await api.resetOppiPromptText(name: name)
                texts = texts.map { $0.name == name ? text : $0 }
            } catch {
                resetError = error.localizedDescription
                setNeedsUpdateProperties()
            }
        }
    }

    private func updateReview() {
        let text = reviewing.flatMap { name in texts.first { $0.name == name } }
        let connection = connection
        let title = Self.title(of: text?.name ?? "")
        review.update(
            id: text.map { "prompt-text-\($0.name)" },
            presentation: .sheet,
            root: root,
            clear: { [weak self] in self?.reviewing = nil },
            screen: { [weak self] in
                .controller {
                    ReviewableControlMarkdownViewController(
                        content: text?.content ?? "",
                        domain: .agents,
                        targetId: "oppi-prompt-\(text?.name ?? "")",
                        targetName: title,
                        sourceLabel: (text?.path as NSString?)?.lastPathComponent ?? "",
                        sourcePath: text?.path ?? "",
                        // The session edits Oppi's own file for the text, which a default
                        // text has yet to create.
                        targetPath: text?.path,
                        // As Pi's SYSTEM.md: a text that is still Oppi's default reads as an
                        // editable document whose editor starts from that default, so the first
                        // real edit creates the file and leaving it alone writes nothing.
                        subject: .oppiFile(
                            path: text?.path ?? "",
                            seedText: text?.source == .default ? text?.content : nil
                        ),
                        connection: connection,
                        refreshDocument: {
                            guard let self, let name = text?.name,
                                  let api = connection?.apiClient,
                                  let fresh = try? await api.getOppiPromptTexts().texts else { return nil }
                            self.texts = fresh
                            return fresh.first { $0.name == name }?.content
                        },
                        editSaveMessage: String(localized: "Every new session on this server gets this text.")
                    )
                }
            }
        )
    }

    // MARK: - Words

    static func title(of name: String) -> String {
        switch name {
        case "output-guide": String(localized: "Mobile Output Guide")
        case "docs-hint": String(localized: "Oppi Docs Hint")
        case "cli-hint": String(localized: "Oppi CLI Hint")
        default: name
        }
    }

    static func footer(of text: OppiPromptText) -> String {
        String(localized: "Sessions get this text while its switch in Server Settings is on.")
    }
}
