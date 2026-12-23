import Foundation

// Plugin screens: the views a server's built-in plugins add, listed at their placement (the
// sidebar, Settings, the server menu) and each drawn by the app's one generic list screen from a
// page the server watches for it (`WS /screens/stream`).
// Mirrors `server/src/types/screens.ts`; contract `protocol/screens.json`
// (`PluginScreenProtocolTests`). The vocabulary is open and additive: the row kinds this app
// draws and a page around them, versioned as one integer.

enum PluginScreens {
    /// The vocabulary this app draws (`capabilities.screens.v`). A new row kind is additive and
    /// keeps it: an app that predates the kind draws the row's `fallback` text in its place.
    static let version = 1

    /// The row kinds this app draws, each with the fields it reads; any other kind is a newer
    /// server's, drawn as its `fallback`. A field a kind reads that comes in a shape this app
    /// cannot read stands the row in as its `fallback` too (`PluginScreenRow.drawsAsItself`), so a
    /// button or a confirmation is never dropped silently.
    static let rowFields: [String: Set<String>] = [
        "item": [
            "title", "titleFromLink", "gone", "subtitle", "symbol", "status", "push", "url", "file", "link", "since", "progress", "action", "actions",
            "menu", "detail",
        ],
        "value": ["label", "value", "mono"],
        "text": ["text", "style", "mono", "tone", "selectable"],
        "toggle": ["label", "value", "action", "disabled"],
        "choice": ["label", "value", "options", "action", "disabled"],
        "button": ["title", "role", "action", "url", "confirm", "disabled"],
        "field": ["label", "placeholder", "value", "input"],
        "markdown": ["markdown", "folder", "rev", "loadsLiveData"],
    ]

    static var rowKinds: Set<String> { Set(rowFields.keys) }
}

/// A view as `/server/info` lists it: in `sidebar` (the sidebar and Settings), `serverMenu`, or
/// `chat`.
struct PluginScreenSidebarEntry: Codable, Sendable, Equatable, Hashable {
    let id: String
    let title: String
    /// An SF Symbol from the server's surface icon allow-list.
    let icon: String
    let order: Double
    /// `server`: a sidebar row. `workspace`: the same screen for one host workspace
    /// (`workspace:<id>`), opened from Workspace Settings by `feature`.
    let scopes: [String]
    /// The server switch (`ServerFeature` raw value) the entry belongs to.
    var feature: String?
    /// Set when the entry is listed in Settings instead of the sidebar: Server Settings (scope
    /// `server`) and Workspace Settings (scope `workspace`), and the App Settings page `topic`
    /// names (`voice`) for the window's server.
    var settings: Settings?
    /// The placement that lists it (`placement`); nil from a server before placements.
    var at: String?
    /// A chat view's: what its pill opens it in, `drawer` (above the composer) or `pane` (beside
    /// the chat), and the size it opens at, `narrow`, `regular` or `wide`. A value this app does
    /// not know reads as the default (`opensInPane`, `ChatViewSize`).
    var opens: String?
    var size: String?
    /// A chat view's: its drawer's menu offers Pin. Absent is off.
    var pinnable: Bool?
    /// A `place` view's: the app place whose screen it is (`pinned`), which opens it from that
    /// place's own row, command and links (`WorkspaceUtilityNavTarget.appPlace`).
    var place: String?

    struct Settings: Codable, Sendable, Equatable, Hashable {
        var topic: String?
    }

    /// `sidebar`, `settings`, `serverMenu`, or a newer server's placement this app lists nowhere.
    /// A server before placements sends no `at`: `settings` when the entry has `settings`.
    var placement: String { at ?? (settings == nil ? "sidebar" : "settings") }
}

/// One page of a plugin screen.
struct PluginScreenPage: Decodable, Sendable, Equatable {
    struct State: Decodable, Sendable, Equatable {
        /// `loading`, `empty`, or `failed` (with Retry).
        let kind: String
        var title: String?
        var message: String?
    }

    struct BarItem: Decodable, Sendable, Equatable {
        let id: String
        let title: String
        var symbol: String?
        var action: String?
        var push: String?
        var present: String?
        var disabled: Bool?
    }

    struct Section: Decodable, Sendable, Equatable {
        struct When: Decodable, Sendable, Equatable {
            let field: String
            let `is`: String
        }

        let id: String
        var header: String?
        /// The app adds its own name for the server to the header.
        var namesHost: Bool?
        var footer: String?
        let rows: [PluginScreenRow]
        var when: When?
        /// A fold the header toggles: the state the section opens in. The person's own choice is
        /// kept on the device (`PluginScreenDeviceMemory`). One this app cannot read is an open
        /// section.
        var collapsed: Bool?
        /// `rows` or `tiles`: a collection of its items under a heading. Any other reads as none:
        /// the section's rows as Settings draws them.
        var layout: Layout?
        /// The heading's … menu, on a section with a layout and a header.
        var menu: [PluginScreenMenuEntry]?
        /// Edit moves its items, within it and to any other reorderable section.
        var reorderable: Bool?

        enum Layout: String, Decodable, Sendable { case rows, tiles }

        private enum Keys: String, CodingKey {
            case id, header, namesHost, footer, rows, when, collapsed, layout, menu, reorderable
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            id = try container.decode(String.self, forKey: .id)
            header = try container.decodeIfPresent(String.self, forKey: .header)
            namesHost = try container.decodeIfPresent(Bool.self, forKey: .namesHost)
            footer = try container.decodeIfPresent(String.self, forKey: .footer)
            rows = try container.decode([PluginScreenRow].self, forKey: .rows)
            when = try container.decodeIfPresent(When.self, forKey: .when)
            collapsed = (try? container.decodeIfPresent(Bool.self, forKey: .collapsed)) ?? nil
            layout = (try? container.decodeIfPresent(Layout.self, forKey: .layout)) ?? nil
            menu = PluginScreenMenuEntry.readable(container, .menu)
            reorderable = (try? container.decodeIfPresent(Bool.self, forKey: .reorderable)) ?? nil
        }
    }

    /// Pages of the view to choose between at the top: choosing an option watches its `page` in
    /// place. `selected` names this page's option.
    struct Switcher: Decodable, Sendable, Equatable {
        struct Option: Decodable, Sendable, Equatable {
            let id: String
            let title: String
            let page: String
        }

        let id: String
        let options: [Option]
        let selected: String
    }

    /// Edit in the bar: Done sends `action` the new order of the reorderable sections.
    struct Edit: Decodable, Sendable, Equatable {
        let action: String
    }

    /// The page in one line, for places that list it without opening it (the chat's pill, a
    /// tile's caption): drawn nowhere yet. `since` and `progress` read as an item's.
    struct Summary: Decodable, Sendable, Equatable {
        let title: String
        var subtitle: String?
        var symbol: String?
        var status: PluginScreenRow.Status?
        var since: Double?
        var progress: Double?
    }

    /// A search field in the bar, which filters the item rows on the device.
    struct Search: Decodable, Sendable, Equatable {
        let prompt: String
    }

    struct Submit: Decodable, Sendable, Equatable {
        let title: String
        let action: String
        /// Fields that must be filled, among the shown sections, before Submit turns on.
        var requires: [String]?
    }

    let title: String
    /// One plain sentence under the bar, drawn as a caption above the first section. Absent (or a
    /// shape this app cannot read) draws none.
    var note: String?
    /// One this app cannot read (a newer shape) reads as absent: it is drawn nowhere yet.
    var summary: Summary?
    var state: State?
    var search: Search?
    /// One this app cannot read (a newer shape) reads as absent: the page shows its own option.
    var switcher: Switcher?
    /// One this app cannot read reads as absent: no Edit.
    var edit: Edit?
    var bar: [BarItem]?
    let sections: [Section]
    var submit: Submit?
    /// The page as plain text, when its author wrote one (`oppi view show` prints it).
    var fallback: String?

    private enum Keys: String, CodingKey {
        case title, note, summary, state, search, switcher, edit, bar, sections, submit, fallback
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        title = try container.decode(String.self, forKey: .title)
        note = (try? container.decodeIfPresent(String.self, forKey: .note)) ?? nil
        summary = (try? container.decodeIfPresent(Summary.self, forKey: .summary)) ?? nil
        state = try container.decodeIfPresent(State.self, forKey: .state)
        search = try container.decodeIfPresent(Search.self, forKey: .search)
        switcher = (try? container.decodeIfPresent(Switcher.self, forKey: .switcher)) ?? nil
        edit = (try? container.decodeIfPresent(Edit.self, forKey: .edit)) ?? nil
        bar = try container.decodeIfPresent([BarItem].self, forKey: .bar)
        sections = try container.decode([Section].self, forKey: .sections)
        submit = try container.decodeIfPresent(Submit.self, forKey: .submit)
        fallback = try container.decodeIfPresent(String.self, forKey: .fallback)
    }
}

/// One row. A flat shape for every kind (`PluginScreens.rowFields`); each kind reads its own
/// fields. A kind this app does not know decodes and draws its `fallback` text, or a notice to
/// update the app without one.
///
/// The reader is lenient, so a newer server's rows never fail the page: an unknown kind reads
/// only `kind`, `id` and `fallback`, and a known kind ignores a field it does not know. A field
/// the kind reads that comes in a shape this app cannot read (a later shape of `confirm`, say) is
/// kept in `unreadable`, and the row then draws as an unknown one (`drawsAsItself`): it fails
/// closed, so a button never loses its confirmation and a row never loses its button unseen. So
/// does a known kind that lacks a field it needs.
struct PluginScreenRow: Decodable, Sendable, Equatable, Hashable {
    struct Status: Decodable, Sendable, Equatable, Hashable {
        let text: String
        var symbol: String?
        var tone: String?
    }

    struct Option: Decodable, Sendable, Equatable, Hashable {
        let value: String
        let title: String
        /// Leads the section's footer while this option is chosen.
        var footer: String?
    }

    struct Confirm: Decodable, Sendable, Equatable, Hashable {
        let title: String
        var message: String?
        let button: String
    }

    /// An item's own trailing button or one of its swipe actions: the action it sends for the row,
    /// its title, and what the view's action lends it (`symbol`, `role`, `confirm`, `disabled` with
    /// its pending title while it runs). The server reads its values from the page it sent, so the
    /// app never holds them.
    struct ItemAction: Decodable, Sendable, Equatable, Hashable {
        let id: String
        let title: String
        /// An SF Symbol from the server's surface icon allow-list; a swipe action draws it.
        var symbol: String?
        var role: String?
        var confirm: Confirm?
        var disabled: Bool?
    }

    let kind: String
    let id: String
    /// The row as plain text, its text floor: the author's, or the server's for a row kind newer
    /// than the text floor. This app reads it only for a kind it does not draw.
    var fallback: String?
    var title: String?
    /// An item's `title` stands in for its link's own name: a tile shows a web page's title instead.
    var titleFromLink: Bool?
    /// An item whose place is not there any more: drawn dimmed, opening and dragging nothing; a tap
    /// runs its `action` (`itemAction`), which then draws no button.
    var gone: Bool?
    var subtitle: String?
    /// An item's leading SF Symbol.
    var symbol: String?
    /// An icon the person chose (a saved Agent's), which leads an item instead of its `symbol`.
    /// Decoration: one this app cannot read, or `default`, leaves the symbol, and never stands the
    /// row in as its fallback.
    var icon: IconChoice?
    var status: Status?
    var push: String?
    var url: String?
    /// An item that opens a file on the server's host, by absolute path.
    var file: String?
    /// An item that opens an `oppi://` link through the app's link router.
    var link: String?
    /// An item's start, in epoch milliseconds: the page counts up from it while it shows.
    var since: Double?
    /// An item's progress, 0 to 1: a static bar.
    var progress: Double?
    /// An item's trailing button (`action` on the wire, which other kinds read as a name).
    var itemAction: ItemAction?
    /// An item's button the row draws: its `action`, except a gone item's, which its tap runs.
    var trailingAction: ItemAction? { gone == true ? nil : itemAction }
    /// An item's swipe actions (`actions` on the wire), first nearest the edge; its context menu
    /// offers them too.
    var itemActions: [ItemAction]?
    /// An item's context menu in place of its swipe actions, with submenus and checkmarks.
    var menu: [PluginScreenMenuEntry]?
    /// An item's rows behind its disclosure. Rows inside it carry no detail of their own.
    var detail: [PluginScreenRow]?
    var label: String?
    /// A string for `value`, `choice` and `field`; a bool for `toggle`.
    var value: JSONValue?
    var mono: Bool?
    var text: String?
    var style: String?
    var tone: String?
    var selectable: Bool?
    var action: String?
    var disabled: Bool?
    var options: [Option]?
    var role: String?
    var confirm: Confirm?
    var placeholder: String?
    var input: String?
    /// A `markdown` row's document.
    var markdown: String?
    /// The absolute host folder a `markdown` row's relative data and embeds read from.
    var folder: String?
    /// Changes when the files in `folder` changed: they are read again.
    var rev: String?
    /// A `markdown` row that is the server's own live document: its `datasource:` blocks read
    /// as the page opens, without "Load live data" first (`LiveDocumentModel`).
    var loadsLiveData: Bool?
    /// Fields present on the row in a shape this app cannot read, by wire name.
    var unreadable: Set<String> = []

    private enum Keys: String, CodingKey {
        case kind, id, fallback, title, titleFromLink, gone, subtitle, symbol, icon, status, push, url, file, link, since, progress, actions, menu, detail
        case label, value, mono, text, style, tone
        case selectable, action, disabled, options, role, confirm, placeholder, input, markdown, folder, rev, loadsLiveData
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        kind = try container.decode(String.self, forKey: .kind)
        id = try container.decode(String.self, forKey: .id)
        // A field of a type this app does not expect reads as absent, and is noted as unreadable.
        var unreadable: Set<String> = []
        func read<T: Decodable>(_ key: Keys) -> T? {
            guard container.contains(key) else { return nil }
            if let value = try? container.decodeIfPresent(T.self, forKey: key) { return value }
            if (try? container.decodeNil(forKey: key)) != true { unreadable.insert(key.stringValue) }
            return nil
        }
        fallback = read(.fallback)
        guard PluginScreens.rowKinds.contains(kind) else { return }
        title = read(.title)
        titleFromLink = read(.titleFromLink)
        gone = read(.gone)
        subtitle = read(.subtitle)
        symbol = read(.symbol)
        if kind == "item", let choice = try? container.decodeIfPresent(IconChoice.self, forKey: .icon), choice != .defaultValue {
            icon = choice
        }
        status = read(.status)
        push = read(.push)
        url = read(.url)
        file = read(.file)
        link = read(.link)
        since = read(.since)
        progress = read(.progress)
        detail = read(.detail)
        label = read(.label)
        value = read(.value)
        mono = read(.mono)
        text = read(.text)
        style = read(.style)
        tone = read(.tone)
        selectable = read(.selectable)
        // An item's button is an object; every other kind names its action.
        if kind == "item" {
            itemAction = read(.action)
            itemActions = read(.actions)
            menu = PluginScreenMenuEntry.readable(container, .menu)
        } else {
            action = read(.action)
        }
        disabled = read(.disabled)
        options = read(.options)
        role = read(.role)
        confirm = read(.confirm)
        placeholder = read(.placeholder)
        input = read(.input)
        markdown = read(.markdown)
        folder = read(.folder)
        rev = read(.rev)
        loadsLiveData = read(.loadsLiveData)
        self.unreadable = unreadable
    }

    /// A kind this app draws, with every field that kind needs present and every field it reads
    /// readable (the server's own check in `plugin-screens.ts`); any other row stands in as its
    /// `fallback`.
    var drawsAsItself: Bool {
        guard let fields = PluginScreens.rowFields[kind], unreadable.isDisjoint(with: fields) else { return false }
        return switch kind {
        case "item", "button": title != nil
        case "value": label != nil && stringValue != nil
        case "text": text != nil
        case "toggle": label != nil && value.map { if case .bool = $0 { true } else { false } } == true
        case "choice": label != nil && stringValue != nil && options?.isEmpty == false
        case "field": true
        case "markdown": markdown != nil
        default: false
        }
    }

    /// The rows an item shows when its disclosure is open; none for any other row.
    var detailRows: [PluginScreenRow] { kind == "item" ? detail ?? [] : [] }

    var stringValue: String? {
        if case .string(let text) = value { return text }
        return nil
    }

    var boolValue: Bool {
        if case .bool(let flag) = value { return flag }
        return false
    }
}

/// One entry of a section's header menu or an item's context menu: an action the app sends for
/// the row or section with the values it carries (which only choose among the page's entries),
/// a page it opens, or a group of entries (a submenu, or `inline` a run set apart by separators).
enum PluginScreenMenuEntry: Decodable, Sendable, Equatable, Hashable {
    case action(PluginScreenRow.ItemAction, values: [PluginScreenValue], checked: Bool)
    case page(title: String, symbol: String?, push: String?, present: String?)
    case group(title: String?, symbol: String?, inline: Bool, children: [PluginScreenMenuEntry])

    private enum Keys: String, CodingKey { case id, title, symbol, values, checked, push, present, inline, children }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let symbol = try container.decodeIfPresent(String.self, forKey: .symbol)
        if container.contains(.children) {
            self = .group(
                title: try container.decodeIfPresent(String.self, forKey: .title),
                symbol: symbol,
                inline: try container.decodeIfPresent(Bool.self, forKey: .inline) ?? false,
                children: Self.readable(container, .children) ?? []
            )
        } else if container.contains(.id) {
            let values = try container.decodeIfPresent([String: JSONValue].self, forKey: .values) ?? [:]
            self = .action(
                try PluginScreenRow.ItemAction(from: decoder),
                values: values.keys.sorted().compactMap { key in values[key].map { PluginScreenValue(field: key, value: $0) } },
                checked: try container.decodeIfPresent(Bool.self, forKey: .checked) ?? false
            )
        } else {
            let push = try container.decodeIfPresent(String.self, forKey: .push)
            let present = try container.decodeIfPresent(String.self, forKey: .present)
            guard push != nil || present != nil else { throw DecodingError.dataCorruptedError(
                forKey: .push, in: container, debugDescription: "A menu entry with no action, page or entries"
            ) }
            self = .page(title: try container.decode(String.self, forKey: .title), symbol: symbol, push: push, present: present)
        }
    }

    /// A menu's entries that this app can read: one in a newer or broken shape is left out, so an
    /// entry is never sent without the confirmation it carries. Nil without a menu.
    static func readable<K: CodingKey>(_ container: KeyedDecodingContainer<K>, _ key: K) -> [Self]? {
        guard let entries = try? container.decodeIfPresent([Lenient].self, forKey: key) else { return nil }
        return entries.compactMap(\.entry)
    }

    /// The action entries of `entries`, their groups' included.
    static func actions(in entries: [Self]) -> [PluginScreenRow.ItemAction] {
        entries.flatMap { entry -> [PluginScreenRow.ItemAction] in
            switch entry {
            case .action(let action, _, _): [action]
            case .page: []
            case .group(_, _, _, let children): actions(in: children)
            }
        }
    }

    private struct Lenient: Decodable {
        let entry: PluginScreenMenuEntry?
        init(from decoder: Decoder) { entry = try? PluginScreenMenuEntry(from: decoder) }
    }
}

/// Edit's new order of one reorderable section: its id and its items' ids in order.
struct PluginScreenOrder: Codable, Sendable, Equatable {
    let section: String
    let items: [String]
}

/// What an action asks the app to do next: pop this page, push another, or present one.
struct PluginScreenNav: Codable, Sendable, Equatable {
    let kind: String
    var page: String?
}

/// A draft value or a toggle's new state, by row id.
struct PluginScreenValue: Codable, Sendable, Equatable, Hashable {
    let field: String
    let value: JSONValue
}

enum PluginScreenClientMessage: Encodable, Equatable {
    /// `draws`: on an item's watch, what the app can show it as (`PlaceItemPage.draws`).
    case watch(watch: String, entry: String, scope: String, page: String, draws: [String]? = nil)
    case unwatch(watch: String)
    /// `section`: the section whose header menu asked; `order`: Edit's new order.
    case act(
        watch: String, call: String, action: String, row: String?, section: String? = nil, values: [PluginScreenValue]?,
        order: [PluginScreenOrder]? = nil
    )

    private enum Keys: String, CodingKey { case type, watch, entry, scope, page, v, draws, call, action, row, section, values, order }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case let .watch(watch, entry, scope, page, draws):
            try container.encode("watch", forKey: .type)
            try container.encode(watch, forKey: .watch)
            try container.encode(entry, forKey: .entry)
            try container.encode(scope, forKey: .scope)
            try container.encode(page, forKey: .page)
            try container.encode(PluginScreens.version, forKey: .v)
            try container.encodeIfPresent(draws, forKey: .draws)
        case let .unwatch(watch):
            try container.encode("unwatch", forKey: .type)
            try container.encode(watch, forKey: .watch)
        case let .act(watch, call, action, row, section, values, order):
            try container.encode("act", forKey: .type)
            try container.encode(watch, forKey: .watch)
            try container.encode(call, forKey: .call)
            try container.encode(action, forKey: .action)
            try container.encodeIfPresent(row, forKey: .row)
            try container.encodeIfPresent(section, forKey: .section)
            try container.encodeIfPresent(values, forKey: .values)
            try container.encodeIfPresent(order, forKey: .order)
        }
    }
}

enum PluginScreenServerMessage: Decodable {
    case value(watch: String, value: JSONValue)
    case ops(watch: String, ops: [ConversationDocOp])
    /// The page's new value was refused; the app keeps the last one.
    case failed(watch: String, message: String)
    /// `gone`, `off`, or `unsupported`.
    case ended(watch: String, reason: String)
    case result(call: String, ok: Bool, message: String?, nav: PluginScreenNav?)
    case authRenewResult(StreamAuthRenewResult)
    case unknown

    private enum Keys: String, CodingKey { case type, watch, value, ops, message, reason, call, ok, nav }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let watch = { try container.decode(String.self, forKey: .watch) }
        switch try container.decode(String.self, forKey: .type) {
        case "value": self = .value(watch: try watch(), value: try container.decode(JSONValue.self, forKey: .value))
        case "ops": self = .ops(watch: try watch(), ops: try container.decode([ConversationDocOp].self, forKey: .ops))
        case "failed": self = .failed(watch: try watch(), message: try container.decode(String.self, forKey: .message))
        case "ended": self = .ended(watch: try watch(), reason: try container.decode(String.self, forKey: .reason))
        case "result":
            self = .result(
                call: try container.decode(String.self, forKey: .call),
                ok: try container.decode(Bool.self, forKey: .ok),
                message: try container.decodeIfPresent(String.self, forKey: .message),
                nav: try container.decodeIfPresent(PluginScreenNav.self, forKey: .nav)
            )
        case "auth_renew_result": self = .authRenewResult(try StreamAuthRenewResult(from: decoder))
        default: self = .unknown
        }
    }
}

/// The app's copy of one watched page: the first value, then each ops frame applied to it in
/// order (`ChordDelta`, as the conversation replica does). A frame that does not apply leaves the
/// copy unfaithful: watch again for a fresh value.
struct PluginScreenReplica: Equatable {
    private(set) var document: JSONValue?

    /// Applies a `value` or `ops` frame and returns the page it leaves.
    mutating func apply(_ message: PluginScreenServerMessage) throws -> PluginScreenPage? {
        try apply(message, as: PluginScreenPage.self)
    }

    /// The same for an entry whose value is not a page (`ServerPlaces`).
    mutating func apply<Value: Decodable>(_ message: PluginScreenServerMessage, as type: Value.Type) throws -> Value? {
        switch message {
        case .value(_, let value):
            document = value
        case .ops(_, let ops):
            try ChordDelta.apply(ops, to: &document)
        default:
            return nil
        }
        guard let document else { return nil }
        return try JSONDecoder().decode(type, from: JSONEncoder().encode(document))
    }
}
