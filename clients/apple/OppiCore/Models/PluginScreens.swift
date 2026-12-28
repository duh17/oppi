import Foundation

// Plugin screens: the views a server's built-in plugins add, listed at their placement (the
// sidebar, Settings, the server menu) and each drawn by the app's one generic list screen from a
// page the server watches for it (`WS /screens/stream`).
// Mirrors `server/src/shared/types/screens.ts`; contract `protocol/screens.json`
// (`PluginScreenProtocolTests`). The vocabulary is open and additive: the row kinds this app
// draws and a page around them, versioned as one integer.

enum PluginScreens {
    /// The vocabulary this app draws (`capabilities.screens.v`). A new row kind is additive and
    /// keeps it: an app that predates the kind draws the row's `fallback` text in its place.
    static let version = 1

    /// What this app says it draws besides what every app does (`watch.draws`): cards, their buttons by
    /// meaning, their files, Undo, and buttons that float.
    static let draws = ["cards"]

    /// The row kinds this app draws, each with the fields it reads; any other kind is a newer
    /// server's, drawn as its `fallback`. A field a kind reads that comes in a shape this app
    /// cannot read stands the row in as its `fallback` too (`PluginScreenRow.drawsAsItself`), so a
    /// button or a confirmation is never dropped silently.
    static let rowFields: [String: Set<String>] = [
        "item": [
            "title", "titleFromLink", "gone", "subtitle", "symbol", "status", "push", "url", "file", "link", "place", "placeItem", "at", "since", "progress", "action", "actions",
            "menu", "detail", "tallies", "artifacts", "home",
        ],
        "counts": ["counts", "closed"],
        "session": ["title", "at", "mark", "reason", "place"],
        "value": ["label", "value", "mono"],
        "text": ["text", "style", "mono", "tone", "selectable"],
        "toggle": ["label", "value", "action", "disabled"],
        "choice": ["label", "value", "options", "action", "disabled", "several"],
        "button": ["title", "role", "action", "url", "confirm", "disabled", "undo"],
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
    /// A chat view's: its summary's `tallies` stand on the chat's row in session lists. Absent is off.
    var inLists: Bool?
    /// A chat view's: it belongs to every chat of its server and stands in the chat's … menu. Absent is off. The chat's
    /// index says whether the chat has a pill of it, too or instead.
    var inMenu: Bool?
    /// A sidebar view's: a number or a few words can stand beside its row (`SidebarLive`).
    var live: Bool?
    /// A chat view's: behind the lock of its chat its page goes whole. Absent is off: its rows' titles stay.
    var lockedWhole: Bool?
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
        /// What it means (`PageButtonMeaning`).
        var meaning: String?
        var action: String?
        var push: String?
        var present: String?
        var disabled: Bool?

        private enum CodingKeys: String, CodingKey {
            case id, title, symbol, meaning = "as", action, push, present, disabled
        }
    }

    struct Section: Decodable, Sendable, Equatable {
        struct When: Decodable, Sendable, Equatable {
            let field: String
            let `is`: String
        }

        /// `title` as a row that shows more in place: the page's rows past the first `after`, then those of
        /// `page`, whose section of this id goes on from here.
        struct More: Decodable, Sendable, Equatable {
            var after: Int?
            let title: String
            var page: String?
        }

        let id: String
        var header: String?
        /// The app adds its own name for the server to the header.
        var namesHost: Bool?
        var footer: String?
        var rows: [PluginScreenRow]
        var when: When?
        /// A fold the header toggles: the state the section opens in. The person's own choice is
        /// kept on the device (`PluginScreenDeviceMemory`). One this app cannot read is an open
        /// section.
        var collapsed: Bool?
        /// One this app cannot read shows every row.
        var more: More?
        /// `rows` or `tiles`: a collection of its items under a heading. Any other reads as none:
        /// the section's rows as Settings draws them.
        var layout: Layout?
        /// The heading's … menu, on a section with a layout and a header.
        var menu: [PluginScreenMenuEntry]?
        /// Edit moves its items, within it and to any other reorderable section.
        var reorderable: Bool?
        /// Its rows are one card about one thing; an item that comes first is its head.
        var card: Bool?
        /// The card's head.
        var head: PluginScreenRow? { card == true && rows.first?.kind == "item" ? rows.first : nil }

        enum Layout: String, Decodable, Sendable { case rows, tiles }

        private enum Keys: String, CodingKey {
            case id, header, namesHost, footer, rows, when, collapsed, more, layout, menu, reorderable, card
        }

        /// A section of the app's own on the page.
        init(id: String, rows: [PluginScreenRow]) {
            self.id = id
            self.rows = rows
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
            more = (try? container.decodeIfPresent(More.self, forKey: .more)) ?? nil
            layout = (try? container.decodeIfPresent(Layout.self, forKey: .layout)) ?? nil
            menu = PluginScreenMenuEntry.readable(container, .menu)
            reorderable = (try? container.decodeIfPresent(Bool.self, forKey: .reorderable)) ?? nil
            card = ((try? container.decodeIfPresent(Bool.self, forKey: .card)) ?? nil).flatMap {
                $0 && layout == nil && !rows.isEmpty ? true : nil
            }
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
    /// tile's caption). `since` and `progress` read as an item's; `tallies` stand in their tones.
    struct Summary: Decodable, Sendable, Equatable {
        let title: String
        var subtitle: String?
        var symbol: String?
        var status: PluginScreenRow.Status?
        var since: Double?
        var progress: Double?
        var tallies: [PluginScreenTally]?
    }

    /// A search field in the bar, which filters the item rows on the device.
    struct Search: Decodable, Sendable, Equatable {
        let prompt: String
    }

    struct Submit: Decodable, Sendable, Equatable {
        let title: String
        /// Drawn where it floats (`PluginScreenPage.foot`).
        var symbol: String?
        let action: String
        /// Fields that must be filled, among the shown sections, before Submit turns on.
        var requires: [String]?
        /// Rows of which one must hold an answer.
        var requiresAny: [String]?
    }

    var title: String
    /// One plain sentence under the bar, drawn as a caption above the first section. Absent (or a
    /// shape this app cannot read) draws none.
    var note: String?
    /// How many things the note speaks of: it is then the heading of the first card.
    var noteCount: Int?
    /// One this app cannot read (a newer shape) reads as absent: it is drawn nowhere yet.
    var summary: Summary?
    var state: State?
    var search: Search?
    /// One this app cannot read (a newer shape) reads as absent: the page shows its own option.
    var switcher: Switcher?
    /// One this app cannot read reads as absent: no Edit.
    var edit: Edit?
    var bar: [BarItem]?
    var sections: [Section]
    var submit: Submit?
    /// Ids of the button rows that float over the end of the page, a form's submit beside them.
    var foot: [String]?
    /// The page as plain text, when its author wrote one (`oppi view show` prints it).
    var fallback: String?

    private enum Keys: String, CodingKey {
        case title, note, noteCount, summary, state, search, switcher, edit, bar, sections, submit, foot, fallback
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
        noteCount = (try? container.decodeIfPresent(Int.self, forKey: .noteCount)) ?? nil
        foot = (try? container.decodeIfPresent([String].self, forKey: .foot)) ?? nil
        fallback = try container.decodeIfPresent(String.self, forKey: .fallback)
    }
}

/// How many of something: a word and its number, as a chat view's pill and a session's row draw them.
struct PluginScreenTally: Decodable, Sendable, Equatable, Hashable {
    let title: String
    let value: Int
    var tone: String?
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
        /// Drawn beside the option where every option is in sight (`PluginScreenRow.open`).
        var why: String?
        var recommended: Bool?
        var file: Artifact?
    }

    /// Who asks or tells, and the project it is about.
    struct From: Decodable, Sendable, Equatable, Hashable {
        let title: String
        var symbol: String?
        var place: String?
        /// Decoration: one this app cannot read leaves the app's own icon.
        var placeIcon: IconChoice?

        private enum CodingKeys: String, CodingKey { case title, symbol, place, placeIcon }

        init(title: String, symbol: String? = nil, place: String? = nil, placeIcon: IconChoice? = nil) {
            self.title = title
            self.symbol = symbol
            self.place = place
            self.placeIcon = placeIcon
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            title = try container.decode(String.self, forKey: .title)
            symbol = try container.decodeIfPresent(String.self, forKey: .symbol)
            place = try container.decodeIfPresent(String.self, forKey: .place)
            placeIcon = ((try? container.decodeIfPresent(IconChoice.self, forKey: .placeIcon)) ?? nil)
                .flatMap { $0 == .defaultValue ? nil : $0 }
        }
    }

    /// A file an item or an option is about: `file` is an absolute path on the server's host, or with
    /// `session` a path in that chat's folder.
    struct Artifact: Decodable, Sendable, Equatable, Hashable {
        let file: String
        var session: String?
        let name: String
        var size: Int?
        var kind: String?
        /// Changes with its content: it is read again.
        var rev: String?
    }

    struct Confirm: Decodable, Sendable, Equatable, Hashable {
        let title: String
        var message: String?
        let button: String
    }

    /// One count of a `counts` row: its number and word in its tone, the rows it opens in place,
    /// and the page that holds them all when there are more (or no inline rows).
    struct Count: Decodable, Sendable, Equatable, Hashable {
        let id: String
        let title: String
        let value: Int
        var tone: String?
        var rows: [PluginScreenRow]?
        var push: String?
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
        /// What it means (`PageButtonMeaning`).
        var meaning: String?
        var confirm: Confirm?
        var disabled: Bool?
        /// False: a full swipe never runs it.
        var fullSwipe: Bool?
        /// The app holds it a few seconds, with Undo in its place.
        var undo: Bool?
        /// What is asked before it runs: nothing where Undo follows.
        var question: Confirm? { undo == true ? nil : confirm }

        private enum CodingKeys: String, CodingKey {
            case id, title, symbol, role, meaning = "as", confirm, disabled, fullSwipe, undo
        }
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
    /// An icon the person chose (a saved Agent's, a place's), which leads an item instead of its `symbol`.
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
    /// An item that opens a place of the server's tree by its id, or with `placeItem` that item of it.
    var place: String?
    var placeItem: String?
    var opensPlace: Bool { place != nil && placeItem == nil }
    /// An item that leads to another page, which an arrow at its end says: one of its own view, a place's, or
    /// a view's a link names. A chat, a file or a web page has none, as in the app's own lists.
    var opensPage: Bool {
        if push != nil || opensPlace { return true }
        guard let link, let url = URL(string: link), case .success(let decoded)? = PaneLinkCodec.decode(url),
              case .panel = decoded.route else { return false }
        return true
    }
    /// When an item last did something, in epoch milliseconds: the app words it and keeps it current.
    var at: Double?
    /// A session's one mark, in the wire's word (`SessionMark`); one this app does not know is none.
    var mark: String?
    /// Why a session's last run failed.
    var reason: String?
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
    /// On an item of a chat's index: its view's summary tallies.
    var tallies: [PluginScreenTally]?
    /// How what an item tells of stands: `failed`, `waiting` or `done`; any other word is none.
    var state: String?
    /// Who asks or tells, on an item.
    var from: From?
    /// The chat and the project an item is about, for the locks: its link may name a chat this device does not
    /// list, or none. One that names neither is about something the server can't place.
    var home: ServerThing.Home?
    /// What an item made or is about.
    var artifacts: [Artifact]?
    /// What a button means (`as` on the wire); a word this app does not know is a normal one.
    var meaning: String?
    /// A button the app holds a few seconds, with Undo in its place.
    var undo: Bool?
    /// What is asked before a button runs: nothing where Undo follows.
    var question: Confirm? { undo == true ? nil : confirm }
    /// A choice whose options are all in sight.
    var open: Bool?
    /// An open choice of any number: each option is a switch of its own, by its `value`.
    var several: Bool?
    /// A `counts` row's counts, side by side.
    var counts: [Count]?
    /// Ids of rows to show while no count is open, in order.
    var closed: [String]?
    var label: String?
    /// A string for `value`, `choice` and `field`; a bool for `toggle`.
    var value: JSONValue?
    var mono: Bool?
    var text: String?
    var style: String?
    var tone: String?
    var selectable: Bool?
    /// On a text: the request that takes a yes signed on this device, by its id, which a card opens in place of
    /// the text where the server takes such a yes. One this app cannot read leaves the text.
    var approval: String?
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
        case kind, id, fallback, title, mark, reason, titleFromLink, gone, subtitle, symbol, icon, status, push, url, file, link, place, placeItem, at, since, progress, actions, menu, detail, tallies, counts, closed
        case label, value, mono, text, style, tone
        case selectable, approval, action, disabled, options, role, confirm, placeholder, input, markdown, folder, rev, loadsLiveData
        case state, from, home, artifacts, meaning = "as", undo, open, several
    }

    /// What stands for a row, a card or a page that a lock holds: its name, and nothing it said.
    init(coveredId id: String, name: String, symbol: String) {
        kind = "item"
        self.id = id
        title = name
        self.symbol = symbol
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
        place = read(.place)
        placeItem = read(.placeItem)
        at = read(.at)
        mark = read(.mark)
        reason = read(.reason)
        // It opens its chat, as a link to it does.
        if kind == "session" { link = "oppi://session/\(id)" }
        since = read(.since)
        progress = read(.progress)
        detail = read(.detail)
        tallies = read(.tallies)
        counts = read(.counts)
        closed = read(.closed)
        label = read(.label)
        value = read(.value)
        mono = read(.mono)
        text = read(.text)
        style = read(.style)
        tone = read(.tone)
        selectable = read(.selectable)
        approval = (try? container.decodeIfPresent(String.self, forKey: .approval)) ?? nil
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
        state = read(.state)
        from = read(.from)
        home = read(.home)
        artifacts = read(.artifacts)
        meaning = read(.meaning)
        undo = read(.undo)
        open = read(.open)
        several = read(.several)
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
        case "counts": counts?.isEmpty == false
        case "session": title != nil && at != nil
        case "value": label != nil && stringValue != nil
        case "text": text != nil
        case "toggle": label != nil && value.map { if case .bool = $0 { true } else { false } } == true
        case "choice":
            label != nil && options?.isEmpty == false && (several == true ? open == true && pickedValues != nil : stringValue != nil)
        case "field": true
        case "markdown": markdown != nil
        default: false
        }
    }

    /// The rows an item shows when its disclosure is open; none for any other row.
    var detailRows: [PluginScreenRow] { kind == "item" ? detail ?? [] : [] }

    /// The rows inside a `counts` row, across every count; none for any other row.
    var countRows: [PluginScreenRow] { kind == "counts" ? (counts ?? []).flatMap { $0.rows ?? [] } : [] }

    /// Every inner row carried by this row (detail rows on an item, or count rows on a `counts` row).
    var innerRows: [PluginScreenRow] { kind == "counts" ? countRows : detailRows }

    /// Copy of a row with sensitive details, actions, menus, and body text stripped for
    /// locked-chat display (names and counts only).
    func redactingDetails() -> Self {
        var copy = self
        copy.redactDetails()
        return copy
    }

    /// Copy of a session's row that shows its name alone, for a chat locked on this device. Its actions stay: they ask.
    func redactingToName() -> Self {
        var copy = self
        (copy.at, copy.since, copy.mark, copy.reason) = (nil, nil, nil, nil)
        (copy.subtitle, copy.status, copy.progress) = (nil, nil, nil)
        return copy
    }

    private mutating func redactDetails() {
        subtitle = nil
        since = nil
        at = nil
        status = nil
        progress = nil
        detail = nil
        itemAction = nil
        itemActions = nil
        menu = nil
        text = nil
        approval = nil
        value = nil
        markdown = nil
        fallback = nil
        options = nil
        state = nil
        from = nil
        artifacts = nil
        placeholder = nil
        action = nil
        confirm = nil
        reason = nil
        if var counts {
            for i in counts.indices {
                counts[i].rows = counts[i].rows?.map { $0.redactingDetails() }
            }
            self.counts = counts
        }
    }

    /// The picked options of a choice of several.
    var pickedValues: Set<String>? {
        guard case .array(let values) = value else { return nil }
        return Set(values.compactMap { if case .string(let text) = $0 { text } else { nil } })
    }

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
    /// `draws`: on an item's watch, what the app can show it as (`PlaceItemPage.draws`); on a plugin's page,
    /// what it draws besides what every app does (`PluginScreens.draws`).
    case watch(watch: String, entry: String, scope: String, page: String, draws: [String]? = nil)
    case unwatch(watch: String)
    /// `section`: the section whose header menu asked; `order`: Edit's new order; `sharing`: this
    /// device's permissions, on every action, since any may give an AI service the person's words.
    case act(
        watch: String, call: String, action: String, row: String?, section: String? = nil, values: [PluginScreenValue]?,
        order: [PluginScreenOrder]? = nil, sharing: AISharing
    )

    private enum Keys: String, CodingKey { case type, watch, entry, scope, page, v, draws, call, action, row, section, values, order, sharing }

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
        case let .act(watch, call, action, row, section, values, order, sharing):
            try container.encode("act", forKey: .type)
            try container.encode(watch, forKey: .watch)
            try container.encode(call, forKey: .call)
            try container.encode(action, forKey: .action)
            try container.encodeIfPresent(row, forKey: .row)
            try container.encodeIfPresent(section, forKey: .section)
            try container.encodeIfPresent(values, forKey: .values)
            try container.encodeIfPresent(order, forKey: .order)
            try container.encode(sharing, forKey: .sharing)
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
    /// `sharingRequired`: nothing was done, since this device has not allowed who would get it.
    case result(call: String, ok: Bool, message: String?, nav: PluginScreenNav?, sharingRequired: AISharingRequired? = nil)
    case authRenewResult(StreamAuthRenewResult)
    case unknown

    private enum Keys: String, CodingKey { case type, watch, value, ops, message, reason, call, ok, nav, code, sharingRequired }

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
                nav: try container.decodeIfPresent(PluginScreenNav.self, forKey: .nav),
                sharingRequired: try container.decodeIfPresent(String.self, forKey: .code) == AISharingRequired.code
                    ? try container.decodeIfPresent(AISharingRequired.self, forKey: .sharingRequired) : nil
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
