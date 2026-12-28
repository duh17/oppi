import UIKit

/// A button a chat can show in its top bar, or — when it is hidden — offer in
/// the … menu: the five built-in actions, and a plugin view its server lists
/// for every chat's menu (`PluginScreenSidebarEntry`), stored as `view.<id>`.
/// The built-in cases read in the default bar order; a view is placed after
/// them when a layout has never seen it.
enum ChatTopBarAction: CaseIterable, Identifiable, Hashable {
    case files
    case git
    case outline
    case context
    case terminal
    case view(String)

    /// The built-in actions only, in their default order. A server's views are
    /// not here: they are passed to `BarLayout.placingUnseen`.
    static let allCases: [Self] = [.files, .git, .outline, .context, .terminal]

    var id: String { rawValue }

    private static let viewPrefix = "view."

    /// The stored form: the built-ins' names unchanged, a view `view.<id>`.
    var rawValue: String {
        switch self {
        case .files: "files"
        case .git: "git"
        case .outline: "outline"
        case .context: "context"
        case .terminal: "terminal"
        case .view(let id): Self.viewPrefix + id
        }
    }

    init?(rawValue: String) {
        if rawValue.hasPrefix(Self.viewPrefix) {
            let id = String(rawValue.dropFirst(Self.viewPrefix.count))
            guard !id.isEmpty else { return nil }
            self = .view(id)
        } else if let builtIn = Self.allCases.first(where: { $0.rawValue == rawValue }) {
            self = builtIn
        } else {
            return nil
        }
    }

    /// The panel it opens in a tab; nil for the terminal, which is a page of its own.
    var panel: ChatPanel? {
        switch self {
        case .files: .files
        case .git: .git
        case .outline: .outline
        case .context: .context
        case .terminal: nil
        case .view(let id): .panel(id)
        }
    }

    /// What the button and the settings row say. The terminal's label names the
    /// app; the ring's names the panel it opens. A view's title comes from its
    /// server entry (`row(views:)`); without one its id stands in.
    var label: String {
        switch self {
        case .files: String(localized: "Files")
        case .git: String(localized: "Changes")
        case .outline: String(localized: "Outline")
        case .context: String(localized: "Session Info")
        case .terminal: String(localized: "Terminal")
        case .view(let id): id
        }
    }

    /// The spoken purpose of the control, which differs from the label:
    /// "Files" is the panel it opens, and VoiceOver says what that does.
    var accessibilityLabel: String {
        switch self {
        case .files: String(localized: "Open chat files")
        case .git: String(localized: "Open Changes")
        case .outline: String(localized: "Open session outline")
        case .context: String(localized: "Open Session Info")
        case .terminal: String(localized: "Open terminal here")
        case .view(let id): id
        }
    }

    /// Stable identifier on the control, whichever position holds it. Files,
    /// Outline, Terminal, the … menu, and the context ring keep the ids they
    /// had before the bar became reorderable.
    var accessibilityIdentifier: String {
        switch self {
        case .files: "chat.toolbar.files"
        case .git: "chat.toolbar.git"
        case .outline: "chat.toolbar.outline"
        case .context: "chat.toolbar.context"
        case .terminal: "chat.toolbar.terminal"
        case .view(let id): "chat.toolbar.view.\(id)"
        }
    }

    /// Stable identifier on the … menu item for a hidden action.
    var menuIdentifier: String { "chat.toolbar.menu.\(rawValue)" }

    /// The action's image for text at `textStyle`: the one owner for the bar
    /// button (`.subheadline`), the rail item and the Settings → Top Bar row
    /// (`.body`), and the … menu item (nil, below). `isActive` is the open state a
    /// control shows (Files draws filled while its panel is open). Git is the
    /// Git logo, not `arrow.triangle.branch`, which means a branch or a fork
    /// elsewhere in the app; the rest are SF Symbols. Every image is a template,
    /// so it takes its control's tint.
    ///
    /// A nil `textStyle` is the overflow menu: an unconfigured symbol, which the
    /// menu sizes itself, and the logo at the size the menu draws its symbols.
    @MainActor
    func image(textStyle: UIFont.TextStyle?, isActive: Bool = false) -> UIImage? {
        let symbol: String
        switch self {
        case .files: symbol = isActive ? "folder.fill" : "folder"
        case .git: return GitLogoImage.image(textStyle: textStyle)
        case .outline: symbol = "list.bullet"
        case .context: symbol = "chart.pie"
        case .terminal: symbol = "terminal"
        case .view: return nil
        }
        guard let textStyle else { return UIImage(systemName: symbol) }
        return UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(textStyle: textStyle))
    }

    /// A view's picture: its server entry's symbol, or the app's own for
    /// plugins when this iOS has no such symbol.
    @MainActor
    static func viewImage(_ entry: PluginScreenSidebarEntry, configuration: UIImage.SymbolConfiguration?) -> UIImage {
        UIImage.icon(.symbol(entry.icon), configuration) ?? .icon(.entityPlugin, configuration)
    }

    /// The Edit row's title and picture at body size, and a view's title for
    /// the bar and menu. Nil for a view the server does not list; a built-in
    /// always has its row.
    @MainActor
    func row(views: [PluginScreenSidebarEntry]) -> (title: String, image: UIImage?)? {
        switch self {
        case .view(let id):
            guard let entry = views.first(where: { $0.id == id }) else { return nil }
            return (entry.title, Self.viewImage(entry, configuration: UIImage.SymbolConfiguration(textStyle: .body)))
        default:
            return (label, image(textStyle: .body))
        }
    }

    /// The … menu title. Files names the state it would change; the rest name
    /// the panel they open. A view's title comes from its server entry; without
    /// one its id stands in.
    func menuTitle(filesOpen: Bool) -> String {
        switch self {
        case .files:
            if filesOpen { String(localized: "Close Files") } else { String(localized: "Open Files") }
        case .git, .outline, .context, .terminal: label
        case .view(let id): id
        }
    }
}

/// The Git logo (`git-logo` asset; credit in `Resources/GitLogo-LICENSE.txt`)
/// sized to sit beside SF Symbols at a text style. The mark is a solid diamond,
/// so it takes the size SF Symbols gives its own solid diamond (`diamond.fill`)
/// at that style: the size the symbol set balances against the folder, list,
/// and pie beside it (about 20 pt for `.subheadline`). Sized from the font's
/// point size instead, it read as a small blot next to them
/// (`SymbolSizedLogo`).
///
/// A menu draws a plain image at its own size but resizes its symbols; an
/// unconfigured symbol there measures as body text at the small symbol scale
/// (folder 19 pt and list 17 pt wide on iPhone), so the menu's logo is
/// `diamond.fill` at that configuration. What's New draws it at `.title3`.
@MainActor
enum GitLogoImage {
    static func image(textStyle: UIFont.TextStyle?) -> UIImage? {
        image(
            configuration: textStyle.map { UIImage.SymbolConfiguration(textStyle: $0) }
                ?? UIImage.SymbolConfiguration(textStyle: .body, scale: .small),
            fallbackSide: UIFont.preferredFont(forTextStyle: textStyle ?? .body).pointSize
        )
    }

    static func image(configuration: UIImage.SymbolConfiguration, fallbackSide: CGFloat = 20) -> UIImage? {
        SymbolSizedLogo.image(
            named: "git-logo", reference: "diamond.fill", configuration: configuration, fallbackSide: fallbackSide
        )
    }
}

/// Which top bar buttons a chat shows, and in what order (`BarLayout`).
typealias ChatTopBarLayout = BarLayout<ChatTopBarAction>

extension ChatTopBarAction: BarLayoutAction {
    /// The bar without a saved choice: Context (the ring) alone, with Files,
    /// Git, Outline, and Terminal in the menu (Terminal where the workspace has
    /// a folder a shell can start in). The order is still every action, so a
    /// button someone pins lands in a sensible place. An action added after a
    /// layout was saved (Git) is appended to its order and offered in the menu.
    /// With tabs the ring is around the chat's icon, so no button shows.
    static var defaultShown: Set<ChatTopBarAction> { ChatTabsSwitch.level == .off ? [.context] : [] }
    static let unseen = BarLayoutUnseenRule.appendHidden
}

/// Each action is one button, in the bar or in the … menu.
extension ChatTopBarAction: BarSlot {
    var item: Self { self }
}

extension BarSurface where Action == ChatTopBarAction {
    /// Customize for the chat's top bar: Settings → Chat → Top Bar, and the
    /// bar's own … menu. Terminal keeps its row in every chat: a chat without
    /// a workspace folder only leaves it out of that chat's bar. `views` are
    /// the views the server lists for the chat's menu: each listed (when its
    /// server lists it) and placed unseen at the end, off, in the layout read
    /// and in the default Reset restores.
    static func chatTopBar(
        views: [PluginScreenSidebarEntry] = [],
        defaults: UserDefaults = .standard,
        behindAdd: Bool = ChatTabsSwitch.level != .off
    ) -> Self {
        let placed: (ChatTopBarLayout) -> ChatTopBarLayout = { $0.placingUnseen(views.map { .view($0.id) }) }
        return BarSurface(
            title: behindAdd ? String(localized: "Edit Views") : BarCustomizeEntry.title,
            footer: behindAdd
                ? String(localized: "Every view is behind + in a chat, in this order. One turned on also has a button in the bar, while there is room for it. Terminal also needs a folder on your computer to start in. A plugin's view shows only where that computer has the plugin.")
                : String(localized: "A button turned off moves into the … menu, which always stays last. A button that doesn't fit the bar moves there too. Terminal also needs a folder on your computer to start in. A plugin's view shows only where that computer has the plugin."),
            identifierPrefix: "settings.chat.topBar",
            layout: { placed(AppPreferences.ChatTopBar.layout(in: defaults, hasTabs: behindAdd)) },
            defaultLayout: { placed(behindAdd ? .defaultValue : .defaultValue.setting(.context, shown: true)) },
            save: {
                let current = placed(AppPreferences.ChatTopBar.layout(in: defaults, hasTabs: behindAdd))
                AppPreferences.ChatTopBar.preference.save($0, over: current, in: defaults)
            },
            reset: { AppPreferences.ChatTopBar.preference.reset(in: defaults) },
            row: { action in
                let row = action.row(views: views)
                return Row(title: row?.title ?? action.label, image: row?.image)
            },
            isListed: { action in
                switch action {
                case .view(let id): views.contains { $0.id == id }
                default: true
                }
            },
            // The chat's "Chat tools are in the menu" hint points here;
            // reaching the screen is done.
            didOpen: { FeatureEducationTips.markTopBarMoreToolsFound() }
        )
    }
}
