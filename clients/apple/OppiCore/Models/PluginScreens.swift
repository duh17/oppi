import Foundation

// Plugin screens: the views a server's built-in plugins add, listed at their placement (the
// sidebar, Settings, the server menu) and each drawn by the app's one generic list screen from a
// page the server watches for it (`WS /screens/stream`).
// Mirrors `server/src/types/screens.ts`; contract `protocol/screens.json`
// (`PluginScreenProtocolTests`). The vocabulary is open and additive: the eight row kinds this
// app draws and a page around them, versioned as one integer.

enum PluginScreens {
    /// The vocabulary this app draws (`capabilities.screens.v`). A new row kind is additive and
    /// keeps it: an app that predates the kind draws the row's `fallback` text in its place.
    static let version = 1

    /// The row kinds this app draws; any other is a newer server's, drawn as its `fallback`.
    static let rowKinds: Set<String> = ["item", "value", "text", "toggle", "choice", "button", "field", "markdown"]
}

/// A view as `/server/info` lists it: in `sidebar` (the sidebar and Settings) or `serverMenu`.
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
    var state: State?
    var search: Search?
    var bar: [BarItem]?
    let sections: [Section]
    var submit: Submit?
    /// The page as plain text, when its author wrote one (`oppi view show` prints it).
    var fallback: String?
}

/// One row. A flat shape for all eight kinds (`item`, `value`, `text`, `toggle`, `choice`,
/// `button`, `field`, `markdown`); each kind reads its own fields. A kind this app does not know
/// decodes and draws its `fallback` text, or a notice to update the app without one.
///
/// The reader is lenient, so a newer server's rows never fail the page: an unknown kind reads
/// only `kind`, `id` and `fallback`, and a known kind reads a field whose type it does not expect
/// (a later shape of `action`, say) as absent. A known kind that then lacks a field it needs draws
/// as an unknown one (`drawsAsItself`).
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

    let kind: String
    let id: String
    /// The row as plain text, its text floor: the author's, or the server's for a row kind newer
    /// than the text floor. This app reads it only for a kind it does not draw.
    var fallback: String?
    var title: String?
    var subtitle: String?
    /// An item's leading SF Symbol.
    var symbol: String?
    var status: Status?
    var push: String?
    var url: String?
    /// An item that opens a file on the server's host, by absolute path.
    var file: String?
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

    private enum Keys: String, CodingKey {
        case kind, id, fallback, title, subtitle, symbol, status, push, url, file, label, value, mono, text, style, tone
        case selectable, action, disabled, options, role, confirm, placeholder, input, markdown, folder, rev, loadsLiveData
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        kind = try container.decode(String.self, forKey: .kind)
        id = try container.decode(String.self, forKey: .id)
        // A field of a type this app does not expect reads as absent.
        func read<T: Decodable>(_ key: Keys) -> T? { (try? container.decodeIfPresent(T.self, forKey: key)) ?? nil }
        fallback = read(.fallback)
        guard PluginScreens.rowKinds.contains(kind) else { return }
        title = read(.title)
        subtitle = read(.subtitle)
        symbol = read(.symbol)
        status = read(.status)
        push = read(.push)
        url = read(.url)
        file = read(.file)
        label = read(.label)
        value = read(.value)
        mono = read(.mono)
        text = read(.text)
        style = read(.style)
        tone = read(.tone)
        selectable = read(.selectable)
        action = read(.action)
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
    }

    /// A kind this app draws, with every field that kind needs readable (the server's own check
    /// in `plugin-screens.ts`); any other row stands in as its `fallback`.
    var drawsAsItself: Bool {
        switch kind {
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

    var stringValue: String? {
        if case .string(let text) = value { return text }
        return nil
    }

    var boolValue: Bool {
        if case .bool(let flag) = value { return flag }
        return false
    }
}

/// What an action asks the app to do next: pop this page, push another, or present one.
struct PluginScreenNav: Codable, Sendable, Equatable {
    let kind: String
    var page: String?
}

/// A draft value or a toggle's new state, by row id.
struct PluginScreenValue: Codable, Sendable, Equatable {
    let field: String
    let value: JSONValue
}

enum PluginScreenClientMessage: Encodable, Equatable {
    case watch(watch: String, entry: String, scope: String, page: String)
    case unwatch(watch: String)
    case act(watch: String, call: String, action: String, row: String?, values: [PluginScreenValue]?)

    private enum Keys: String, CodingKey { case type, watch, entry, scope, page, v, call, action, row, values }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case let .watch(watch, entry, scope, page):
            try container.encode("watch", forKey: .type)
            try container.encode(watch, forKey: .watch)
            try container.encode(entry, forKey: .entry)
            try container.encode(scope, forKey: .scope)
            try container.encode(page, forKey: .page)
            try container.encode(PluginScreens.version, forKey: .v)
        case let .unwatch(watch):
            try container.encode("unwatch", forKey: .type)
            try container.encode(watch, forKey: .watch)
        case let .act(watch, call, action, row, values):
            try container.encode("act", forKey: .type)
            try container.encode(watch, forKey: .watch)
            try container.encode(call, forKey: .call)
            try container.encode(action, forKey: .action)
            try container.encodeIfPresent(row, forKey: .row)
            try container.encodeIfPresent(values, forKey: .values)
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
        switch message {
        case .value(_, let value):
            document = value
        case .ops(_, let ops):
            try ChordDelta.apply(ops, to: &document)
        default:
            return nil
        }
        guard let document else { return nil }
        return try JSONDecoder().decode(PluginScreenPage.self, from: JSONEncoder().encode(document))
    }
}
