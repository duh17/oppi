import Foundation

/// Stores structured tool result details keyed by tool event ID.
///
/// `tool_end.details` can carry dynamic UI payloads (e.g. chart specs)
/// and is kept outside `ChatItem` to preserve cheap timeline diffs.
@MainActor @Observable
final class ToolDetailsStore {
    private var store: [String: JSONValue] = [:]
    private var calls: [String: NestedToolCalls] = [:]
    private var apps: [String: [McpAppRef]] = [:]

    /// The calls of tool row `id` that have a view, the server's word alone: a tool can't bring one.
    func setApps(_ refs: [McpAppRef], for id: String) {
        if apps[id] ?? [] != refs { apps[id] = refs.isEmpty ? nil : refs }
    }
    func apps(for id: String) -> [McpAppRef] { apps[id] ?? [] }
    var hasApps: Bool { !apps.isEmpty }

    func setNestedCalls(_ nested: NestedToolCalls, for id: String) { calls[id] = nested }
    func nestedCalls(for id: String) -> NestedToolCalls? { calls[id] }

    func set(_ details: JSONValue, for id: String) {
        store[id] = details
    }

    func details(for id: String) -> JSONValue? {
        store[id]
    }

    func remove(for id: String) {
        store.removeValue(forKey: id)
        calls.removeValue(forKey: id)
        apps.removeValue(forKey: id)
    }

    func clearAll() {
        store.removeAll()
        calls.removeAll()
        apps.removeAll()
    }
}
