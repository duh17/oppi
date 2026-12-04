import Foundation

/// What a plugin page keeps on this device, across launches: the sections the person folded or
/// unfolded, and the switcher option they chose last. Folds are kept per server, view and scope,
/// then by section id, so a section folded on one of the view's pages stays folded on every page
/// of the view that shows it (a group folded on All is folded on Work). A switcher's choice is
/// kept per server, view, scope and the page it opened from. A chat view keeps one memory for
/// every chat (scope `session`): its sections are the view's, not the chat's, and the device keeps
/// no key per chat. Only the person's choices are kept: a section they never touched opens as the
/// server says.
struct PluginScreenDeviceMemory {
    static let prefix = "\(AppIdentifiers.subsystem).pluginScreen"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The key `<prefix>.<kind>.<server>|<view>|<scope>[|<page>]`, each part escaped so a `|` in
    /// an id cannot run into the next. A chat's scope (`session:<id>`) is `session`.
    static func key(_ kind: String, server: String, entry: String, scope: String, page: String? = nil) -> String {
        let scope = scope.hasPrefix("session:") ? "session" : scope
        let parts = ([server, entry, scope] + (page.map { [$0] } ?? []))
            .map { $0.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "|", with: "%7C") }
        return "\(prefix).\(kind).\(parts.joined(separator: "|"))"
    }

    /// The person's fold of each section they folded or unfolded in this view, by section id.
    func folds(server: String, entry: String, scope: String) -> [String: Bool] {
        defaults.object(forKey: Self.key("folds", server: server, entry: entry, scope: scope)) as? [String: Bool] ?? [:]
    }

    func setFolded(_ folded: Bool, section: String, server: String, entry: String, scope: String) {
        let key = Self.key("folds", server: server, entry: entry, scope: scope)
        var folds = defaults.object(forKey: key) as? [String: Bool] ?? [:]
        folds[section] = folded
        defaults.set(folds, forKey: key)
    }

    /// The option the person last chose in switcher `switcher`, opened from `page`.
    func chosenOption(switcher: String, server: String, entry: String, scope: String, page: String) -> String? {
        (defaults.object(forKey: Self.key("switcher", server: server, entry: entry, scope: scope, page: page)) as? [String: String])?[switcher]
    }

    func choose(_ option: String, switcher: String, server: String, entry: String, scope: String, page: String) {
        let key = Self.key("switcher", server: server, entry: entry, scope: scope, page: page)
        var chosen = defaults.object(forKey: key) as? [String: String] ?? [:]
        chosen[switcher] = option
        defaults.set(chosen, forKey: key)
    }
}
