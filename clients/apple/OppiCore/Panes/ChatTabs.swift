import Foundation

/// The one switch for chat tabs. Release builds read `ships` alone.
enum ChatTabsSwitch {
    enum Level: Int, Comparable, Sendable {
        case off, beside, everywhere

        static func < (lhs: Level, rhs: Level) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    static let ships: Level = .everywhere

    /// Unit tests set and reset this.
    nonisolated(unsafe) static var override: Level?

    static var level: Level {
        #if DEBUG
        if let override { return override }
        if let raw = UserDefaults.standard.string(forKey: "\(AppIdentifiers.subsystem).test.chatTabs") {
            switch raw {
            case "off": return .off
            case "beside": return .beside
            case "everywhere": return .everywhere
            default: break
            }
        }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return .off }
        return ships
        #else
        return ships
        #endif
    }
}

/// The open tabs of one chat as values: which are open, which is on screen,
/// which one is a preview still waiting to be kept, and what was shown recently.
struct ChatTabs<Content: Hashable>: Equatable {
    /// What to show after the shown tab closes.
    enum After {
        case chat, neighbour
    }

    static var limit: Int { 8 }

    /// The open tabs; the chat itself is never in here.
    private(set) var order: [Content] = []
    /// The tab on screen; nil is the chat.
    private(set) var shown: Content?
    /// At most one, always in `order`.
    private(set) var preview: Content?
    /// Opened without being shown.
    private(set) var new: Set<Content> = []
    /// Most recently shown first.
    private(set) var recency: [Content] = []

    init() {}

    /// Opens `c`. Returns every tab this closed (an old preview, or one past the limit).
    mutating func open(
        _ c: Content,
        preview: Bool,
        shows: Bool = true,
        protecting: Set<Content> = []
    ) -> [Content] {
        var closed: [Content] = []

        if order.contains(c) {
            if !preview, self.preview == c { self.preview = nil }
            if shows { show(c) }
            return closed
        }

        if preview, let old = self.preview, protecting.contains(old) {
            order.append(c)
        } else if preview, let old = self.preview, let oldIndex = order.firstIndex(of: old) {
            closed.append(old)
            removeFromStores(old)
            order.insert(c, at: min(oldIndex, order.count))
        } else {
            order.append(c)
        }

        if preview { self.preview = c }
        if shows {
            show(c)
        } else {
            new.insert(c)
        }

        while order.count > Self.limit {
            let candidate = recency.last { item in
                item != shown && item != c && !protecting.contains(item)
            }
            guard let candidate else { break }
            removeFromStores(candidate)
            closed.append(candidate)
        }
        return closed
    }

    mutating func show(_ c: Content?) {
        guard let c else {
            shown = nil
            return
        }
        guard order.contains(c) else { return }
        shown = c
        new.remove(c)
        recency.removeAll { $0 == c }
        recency.insert(c, at: 0)
    }

    mutating func close(_ c: Content, then: After) -> Bool {
        guard let index = order.firstIndex(of: c) else { return false }
        let wasShown = shown == c
        let before = index > 0 ? order[index - 1] : nil
        let after = index + 1 < order.count ? order[index + 1] : nil
        removeFromStores(c)
        if wasShown {
            switch then {
            case .chat:
                shown = nil
            case .neighbour:
                if let before {
                    show(before)
                } else if let after {
                    show(after)
                }
            }
        }
        return true
    }

    mutating func closeOthers(than c: Content, protecting: Set<Content> = []) -> [Content] {
        let keep = protecting.union([c])
        let closed = order.filter { !keep.contains($0) }
        let closedShown = shown.map { closed.contains($0) } ?? false
        for item in closed { removeFromStores(item) }
        if closedShown {
            if order.contains(c) {
                show(c)
            } else {
                shown = nil
            }
        }
        return closed
    }

    mutating func closeAll(protecting: Set<Content> = []) -> [Content] {
        let closed = order.filter { !protecting.contains($0) }
        let keptShown = shown.map { !closed.contains($0) } ?? false
        for item in closed { removeFromStores(item) }
        if !keptShown { shown = nil }
        return closed
    }

    /// Turns a preview into a tab of its own.
    mutating func keep(_ c: Content) {
        if preview == c { preview = nil }
    }

    /// Walks the row "chat, then `order`", stopping at both ends.
    mutating func step(by delta: Int) {
        let row: [Content?] = [nil] + order.map(Optional.some)
        let current = shown.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        let target = min(max(current + delta, 0), row.count - 1)
        show(row[target])
    }

    /// The same tabs with `change` made to each content, which must stay equal to itself.
    func map(_ change: (Content) -> Content) -> Self {
        var tabs = self
        tabs.order = order.map(change)
        tabs.shown = shown.map(change)
        tabs.preview = preview.map(change)
        tabs.new = Set(new.map(change))
        tabs.recency = recency.map(change)
        return tabs
    }

    private mutating func removeFromStores(_ c: Content) {
        order.removeAll { $0 == c }
        new.remove(c)
        recency.removeAll { $0 == c }
        if preview == c { preview = nil }
        if shown == c { shown = nil }
    }
}

extension ChatTabs: Sendable where Content: Sendable {}

/// What each chat remembers of its tabs between visits.
struct ChatTabsMemory<Key: Hashable, Content: Hashable> {
    static var limit: Int { 12 }

    private var stored: [Key: ChatTabs<Content>] = [:]
    /// Oldest stored first.
    private var order: [Key] = []

    init() {}

    mutating func store(_ tabs: ChatTabs<Content>, for key: Key) {
        guard !tabs.order.isEmpty else {
            forget(key)
            return
        }
        if stored[key] != nil {
            order.removeAll { $0 == key }
        }
        stored[key] = tabs
        order.append(key)
        while order.count > Self.limit {
            let oldest = order.removeFirst()
            stored.removeValue(forKey: oldest)
        }
    }

    func tabs(for key: Key) -> ChatTabs<Content>? {
        stored[key]
    }

    mutating func forget(_ key: Key) {
        stored.removeValue(forKey: key)
        order.removeAll { $0 == key }
    }
}

extension ChatTabsMemory: Sendable where Key: Sendable, Content: Sendable {}
